import Foundation

/// Symbol category used in the code editor's Document Symbol Outline.
public enum DocumentSymbolKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case typeAlias
    case interface
    case `protocol`
    case trait
    case `class`
    case `struct`
    case `enum`
    case actor
    case `extension`
    case module
    case function
    case method
    case constructor
    case property
    case constant
    case variable
    case heading
    case selector
    case key
}

/// Supported file languages for `DocumentSymbolOutlineExtractor`.
public enum DocumentSymbolLanguage: String, Sendable, Equatable, Hashable, CaseIterable {
    case typescript
    case javascript
    case swift
    case rust
    case python
    case go
    case markdown
    case json
    case yaml
    case toml
    case css
    case html
    case shell
    case sql

    /// Detects the outline language from `filePath`'s extension.
    public static func detect(filePath: String) -> DocumentSymbolLanguage? {
        let ext = URL(fileURLWithPath: filePath).pathExtension.lowercased()
        switch ext {
        case "ts", "tsx", "mts", "cts":
            return .typescript
        case "js", "jsx", "mjs", "cjs":
            return .javascript
        case "swift":
            return .swift
        case "rs":
            return .rust
        case "py":
            return .python
        case "go":
            return .go
        case "md", "markdown", "mdx":
            return .markdown
        case "json", "jsonc":
            return .json
        case "yaml", "yml":
            return .yaml
        case "toml":
            return .toml
        case "css", "scss":
            return .css
        case "html", "htm":
            return .html
        case "sh", "bash", "zsh":
            return .shell
        case "sql":
            return .sql
        default:
            return nil
        }
    }
}

/// Hierarchical document symbol extracted from source code or structured text.
public struct DocumentSymbolItem: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let kind: DocumentSymbolKind
    public let keywordLabel: String
    public let line: Int
    public let column: Int
    public let endLine: Int?
    public let children: [DocumentSymbolItem]

    public init(
        id: String,
        name: String,
        kind: DocumentSymbolKind,
        keywordLabel: String,
        line: Int,
        column: Int,
        endLine: Int? = nil,
        children: [DocumentSymbolItem] = []
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.keywordLabel = keywordLabel
        self.line = line
        self.column = column
        self.endLine = endLine
        self.children = children
    }
}

/// Flattened row used for filtered or unfiltered outline rendering.
public struct FlattenedSymbolRow: Sendable, Equatable, Identifiable {
    public let id: String
    public let symbol: DocumentSymbolItem
    public let depth: Int

    public init(id: String? = nil, symbol: DocumentSymbolItem, depth: Int) {
        self.id = id ?? symbol.id
        self.symbol = symbol
        self.depth = depth
    }
}

/// Pure Swift 6 document symbol outline extractor across code, markup, and config languages.
public enum DocumentSymbolOutlineExtractor {
    public static let maxScannedUTF8Bytes = 512 * 1024
    public static let defaultMaxSymbols = 1_000
    private static let maxStructuredConfigDepth = 4

    // MARK: - Public API

    /// Extracts a hierarchical symbol tree from `text` using language rules inferred from `filePath`.
    public static func extract(
        text: String,
        filePath: String,
        maxSymbols: Int = defaultMaxSymbols
    ) -> [DocumentSymbolItem] {
        guard maxSymbols > 0, !text.isEmpty else { return [] }
        guard let language = DocumentSymbolLanguage.detect(filePath: filePath) else {
            return []
        }

        let boundedText = truncateUTF8(text, maxBytes: maxScannedUTF8Bytes)
        let builder = OutlineBuilder(maxSymbols: maxSymbols)

        switch language {
        case .typescript, .javascript:
            let masked = SyntaxLexicalScanner.maskStringsAndComments(in: boundedText, mode: .javascript)
            extractTypeScriptOrJavaScript(masked: masked, builder: builder)
        case .swift:
            let masked = SyntaxLexicalScanner.maskStringsAndComments(in: boundedText, mode: .swift)
            extractSwift(masked: masked, builder: builder)
        case .rust:
            let masked = SyntaxLexicalScanner.maskStringsAndComments(in: boundedText, mode: .rust)
            extractRust(masked: masked, builder: builder)
        case .python:
            let masked = SyntaxLexicalScanner.maskStringsAndComments(in: boundedText, mode: .python)
            extractPython(masked: masked, builder: builder)
        case .go:
            let masked = SyntaxLexicalScanner.maskStringsAndComments(in: boundedText, mode: .go)
            extractGo(masked: masked, builder: builder)
        case .markdown:
            extractMarkdown(text: boundedText, builder: builder)
        case .json:
            extractJSON(original: boundedText, builder: builder)
        case .yaml:
            let masked = SyntaxLexicalScanner.maskStringsAndComments(in: boundedText, mode: .yaml)
            extractYAML(original: boundedText, masked: masked, builder: builder)
        case .toml:
            let masked = SyntaxLexicalScanner.maskStringsAndComments(in: boundedText, mode: .toml)
            extractTOML(original: boundedText, masked: masked, builder: builder)
        case .css:
            let masked = SyntaxLexicalScanner.maskStringsAndComments(in: boundedText, mode: .css)
            extractCSS(masked: masked, builder: builder)
        case .html:
            extractHTML(original: boundedText, builder: builder)
        case .shell:
            let masked = SyntaxLexicalScanner.maskStringsAndComments(in: boundedText, mode: .shell)
            extractShell(masked: masked, builder: builder)
        case .sql:
            let masked = SyntaxLexicalScanner.maskStringsAndComments(in: boundedText, mode: .sql)
            extractSQL(masked: masked, builder: builder)
        }

        return builder.build()
    }

    /// Flattens `items` in depth-first pre-order, optionally filtering by case-insensitive `query`
    /// while preserving ancestor rows whenever any descendant matches.
    public static func flatten(
        _ items: [DocumentSymbolItem],
        query: String = ""
    ) -> [FlattenedSymbolRow] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows: [FlattenedSymbolRow] = []
        flattenRecursive(items, depth: 0, query: trimmed, into: &rows)
        return rows
    }

    /// Returns the ID of the deepest symbol enclosing `cursorLine` (1-indexed),
    /// using `line...(endLine ?? nextSiblingLine - 1)`.
    public static func activeSymbolID(
        in items: [DocumentSymbolItem],
        cursorLine: Int
    ) -> String? {
        guard cursorLine >= 1, !items.isEmpty else { return nil }
        return findActiveSymbolID(in: items, cursorLine: cursorLine, parentEndLine: Int.max)
    }

    // MARK: - Flatten & Active Lookup Helpers

    private static func flattenRecursive(
        _ items: [DocumentSymbolItem],
        depth: Int,
        query: String,
        into rows: inout [FlattenedSymbolRow]
    ) {
        for item in items {
            if query.isEmpty {
                rows.append(FlattenedSymbolRow(symbol: item, depth: depth))
                flattenRecursive(item.children, depth: depth + 1, query: query, into: &rows)
            } else {
                var childRows: [FlattenedSymbolRow] = []
                flattenRecursive(item.children, depth: depth + 1, query: query, into: &childRows)
                let selfMatches = item.name.range(of: query, options: [.caseInsensitive]) != nil
                if selfMatches || !childRows.isEmpty {
                    rows.append(FlattenedSymbolRow(symbol: item, depth: depth))
                    rows.append(contentsOf: childRows)
                }
            }
        }
    }

    private static func findActiveSymbolID(
        in items: [DocumentSymbolItem],
        cursorLine: Int,
        parentEndLine: Int
    ) -> String? {
        var matchedID: String?
        for index in items.indices {
            let item = items[index]
            let nextSiblingLine = (index + 1 < items.count) ? items[index + 1].line : nil
            let rawEnd: Int
            if let explicitEnd = item.endLine {
                rawEnd = explicitEnd
            } else if let nextSiblingLine {
                rawEnd = nextSiblingLine - 1
            } else {
                rawEnd = parentEndLine
            }
            let effectiveEnd = max(item.line, rawEnd)
            guard cursorLine >= item.line && cursorLine <= effectiveEnd else {
                continue
            }
            if let childMatch = findActiveSymbolID(
                in: item.children,
                cursorLine: cursorLine,
                parentEndLine: effectiveEnd
            ) {
                matchedID = childMatch
            } else {
                matchedID = item.id
            }
        }
        return matchedID
    }

    // MARK: - Internal Tree Builder

    private final class SymbolNode {
        let id: String
        let name: String
        let kind: DocumentSymbolKind
        let keywordLabel: String
        let line: Int
        let column: Int
        var endLine: Int?
        var children: [SymbolNode] = []

        init(
            id: String,
            name: String,
            kind: DocumentSymbolKind,
            keywordLabel: String,
            line: Int,
            column: Int,
            endLine: Int? = nil
        ) {
            self.id = id
            self.name = name
            self.kind = kind
            self.keywordLabel = keywordLabel
            self.line = line
            self.column = column
            self.endLine = endLine
        }

        func toItem() -> DocumentSymbolItem {
            DocumentSymbolItem(
                id: id,
                name: name,
                kind: kind,
                keywordLabel: keywordLabel,
                line: line,
                column: column,
                endLine: endLine,
                children: children.map { $0.toItem() }
            )
        }
    }

    private final class OutlineBuilder {
        private var remainingBudget: Int
        private var usedIDs: Set<String> = []
        private(set) var roots: [SymbolNode] = []

        init(maxSymbols: Int) {
            self.remainingBudget = max(0, maxSymbols)
        }

        var isExhausted: Bool {
            remainingBudget <= 0
        }

        @discardableResult
        func emit(
            name: String,
            kind: DocumentSymbolKind,
            keywordLabel: String,
            line: Int,
            column: Int,
            endLine: Int? = nil,
            parent: SymbolNode? = nil
        ) -> SymbolNode? {
            guard remainingBudget > 0, !name.isEmpty else { return nil }
            remainingBudget -= 1

            let safeLine = max(1, line)
            let safeColumn = max(1, column)
            let baseID = "\(kind.rawValue):\(name):\(safeLine):\(safeColumn)"
            var resolvedID = baseID
            if usedIDs.contains(resolvedID) {
                var suffix = 2
                while usedIDs.contains("\(baseID)#\(suffix)") {
                    suffix += 1
                }
                resolvedID = "\(baseID)#\(suffix)"
            }
            usedIDs.insert(resolvedID)

            let node = SymbolNode(
                id: resolvedID,
                name: name,
                kind: kind,
                keywordLabel: keywordLabel,
                line: safeLine,
                column: safeColumn,
                endLine: endLine
            )
            if let parent {
                parent.children.append(node)
            } else {
                roots.append(node)
            }
            return node
        }

        func build() -> [DocumentSymbolItem] {
            roots.map { $0.toItem() }
        }
    }

    private struct BraceScope {
        let node: SymbolNode
        let bodyBraceDepth: Int
        let allowsNestedDeclarations: Bool
        let kind: DocumentSymbolKind
    }

    private struct PendingBraceHeader {
        let node: SymbolNode
        let expectedDepth: Int
        let allowsNestedDeclarations: Bool
        let kind: DocumentSymbolKind
    }

    // MARK: - String & Line Utilities

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        let utf8View = text.utf8
        var cut = utf8View.index(utf8View.startIndex, offsetBy: maxBytes)
        while cut > utf8View.startIndex && (utf8View[cut] & 0xC0) == 0x80 {
            cut = utf8View.index(before: cut)
        }
        return String(text[..<cut])
    }

    /// Splits `text` strictly on `\n` (LF), stripping a single trailing `\r` (CR) per line so
    /// CRLF files preserve exact 1-to-1 line counts with `SyntaxLexicalScanner.maskStringsAndComments`.
    private static func splitLines(_ text: String) -> [String] {
        let nsText = text as NSString
        let totalLength = nsText.length
        guard totalLength > 0 else { return [] }

        var units = [UInt16](repeating: 0, count: totalLength)
        nsText.getCharacters(&units, range: NSRange(location: 0, length: totalLength))

        var lines: [String] = []
        var lineStart = 0
        for i in 0..<totalLength where units[i] == 10 {
            var lineEnd = i
            if lineEnd > lineStart && units[lineEnd - 1] == 13 {
                lineEnd -= 1
            }
            lines.append(String(utf16CodeUnits: Array(units[lineStart..<lineEnd]), count: lineEnd - lineStart))
            lineStart = i + 1
        }
        var finalEnd = totalLength
        if finalEnd > lineStart && units[finalEnd - 1] == 13 {
            finalEnd -= 1
        }
        lines.append(String(utf16CodeUnits: Array(units[lineStart..<finalEnd]), count: finalEnd - lineStart))
        return lines
    }

    private static func oneIndexedColumn(ofUTF16Offset offset: Int) -> Int {
        max(1, offset + 1)
    }

    private static func trimWhitespace(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespaces)
    }

    private static func leadingIndentWidth(_ line: String) -> Int {
        var width = 0
        for scalar in line.unicodeScalars {
            if scalar == " " {
                width += 1
            } else if scalar == "\t" {
                width += 4
            } else {
                break
            }
        }
        return width
    }

    private static func countDelimiters(
        in line: String,
        braceDelta: inout Int,
        parenDelta: inout Int,
        bracketDelta: inout Int
    ) {
        braceDelta = 0
        parenDelta = 0
        bracketDelta = 0
        for u in line.utf16 {
            switch u {
            case 123: braceDelta += 1   // {
            case 125: braceDelta -= 1   // }
            case 40: parenDelta += 1    // (
            case 41: parenDelta -= 1    // )
            case 91: bracketDelta += 1  // [
            case 93: bracketDelta -= 1  // ]
            default: break
            }
        }
    }

    /// Scans `line` for brace transitions while managing open `BraceScope`s and attaching `pending` header if `{` appears.
    private static func applyBraceTransitions(
        in line: String,
        lineNumber: Int,
        braceDepth: inout Int,
        scopes: inout [BraceScope],
        pending: inout PendingBraceHeader?
    ) {
        var sawSemicolonAtBase = false
        for u in line.utf16 {
            if u == 59 /* ; */ {
                if let p = pending, braceDepth == p.expectedDepth {
                    p.node.endLine = p.node.line
                    pending = nil
                    sawSemicolonAtBase = true
                }
            } else if u == 123 /* { */ {
                braceDepth += 1
                if let p = pending, braceDepth == p.expectedDepth + 1 {
                    scopes.append(
                        BraceScope(
                            node: p.node,
                            bodyBraceDepth: braceDepth,
                            allowsNestedDeclarations: p.allowsNestedDeclarations,
                            kind: p.kind
                        )
                    )
                    pending = nil
                }
            } else if u == 125 /* } */ {
                if let p = pending, braceDepth == p.expectedDepth {
                    p.node.endLine = p.node.line
                    pending = nil
                }
                while let top = scopes.last, braceDepth <= top.bodyBraceDepth {
                    top.node.endLine = lineNumber
                    scopes.removeLast()
                }
                braceDepth = max(0, braceDepth - 1)
            }
        }
        _ = sawSemicolonAtBase
    }

    private static func flushAllScopes(
        _ scopes: inout [BraceScope],
        pending: inout PendingBraceHeader?,
        eofLine: Int
    ) {
        if let p = pending {
            p.node.endLine = p.node.line
            pending = nil
        }
        while let top = scopes.popLast() {
            top.node.endLine = max(top.node.line, eofLine)
        }
    }

    private static func regexMatch(
        _ regex: NSRegularExpression,
        in line: String
    ) -> NSTextCheckingResult? {
        let nsLine = line as NSString
        return regex.firstMatch(in: line, range: NSRange(location: 0, length: nsLine.length))
    }

    private static func captureGroup(
        _ match: NSTextCheckingResult,
        index: Int,
        in line: String
    ) -> (text: String, column: Int)? {
        guard index < match.numberOfRanges else { return nil }
        let range = match.range(at: index)
        guard range.location != NSNotFound, range.length > 0 else { return nil }
        let text = (line as NSString).substring(with: range)
        return (text, oneIndexedColumn(ofUTF16Offset: range.location))
    }

    private static func compileRegex(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression {
        // Compile-time constant patterns validated by unit tests.
        try! NSRegularExpression(pattern: pattern, options: options)
    }

    // MARK: - TypeScript / JavaScript

    private static let tsTypeAliasRegex = compileRegex(
        #"^\s*(?:export\s+)?(?:declare\s+)?type\s+([A-Za-z_$][A-Za-z0-9_$]*)\b"#
    )
    private static let tsInterfaceRegex = compileRegex(
        #"^\s*(?:export\s+)?(?:declare\s+)?interface\s+([A-Za-z_$][A-Za-z0-9_$]*)\b"#
    )
    private static let tsClassRegex = compileRegex(
        #"^\s*(?:export\s+(?:default\s+)?)?(?:declare\s+)?(?:abstract\s+)?class\b(?:\s+([A-Za-z_$][A-Za-z0-9_$]*))?"#
    )
    private static let tsEnumRegex = compileRegex(
        #"^\s*(?:export\s+)?(?:declare\s+)?(?:const\s+)?enum\s+([A-Za-z_$][A-Za-z0-9_$]*)\b"#
    )
    private static let tsNamespaceRegex = compileRegex(
        #"^\s*(?:export\s+)?(?:declare\s+)?(namespace|module)\s+([A-Za-z_$][A-Za-z0-9_$.]*)\b"#
    )
    private static let tsFunctionRegex = compileRegex(
        #"^\s*(?:export\s+(?:default\s+)?)?(?:declare\s+)?(?:async\s+)?function\s*\*?\s*([A-Za-z_$][A-Za-z0-9_$]*)?\s*(?:<[^>]*>)?\s*\("#
    )
    private static let tsVarDeclPrefixRegex = compileRegex(
        #"^\s*(?:export\s+)?(?:declare\s+)?(const|let|var)\s+([A-Za-z_$][A-Za-z0-9_$]*)\b"#
    )
    private static let tsClassMemberConstructorRegex = compileRegex(
        #"^\s*(?:(?:public|private|protected)\s+)?(constructor)\s*\("#
    )
    private static let tsClassMethodRegex = compileRegex(
        #"^\s*(?:(?:public|private|protected|static|abstract|override|async|declare)\s+)*(?:(get|set)\s+)?\*?\s*([A-Za-z_$#][A-Za-z0-9_$]*)\s*(?:<[^>]*>)?\s*\("#
    )
    private static let tsClassPropertyRegex = compileRegex(
        #"^\s*(?:(?:public|private|protected|static|readonly|override|abstract|declare|accessor)\s+)*([A-Za-z_$#][A-Za-z0-9_$]*)\s*[?!]?\s*(?::|=|;)"#
    )

    private static let tsControlFlowKeywords: Set<String> = [
        "if", "else", "for", "while", "do", "switch", "case", "catch", "finally", "try",
        "return", "throw", "new", "super", "this", "typeof", "void", "delete", "await",
        "yield", "import", "export", "function", "class", "interface", "type", "enum",
    ]

    private static func extractTypeScriptOrJavaScript(masked: String, builder: OutlineBuilder) {
        let lines = splitLines(masked)
        var braceDepth = 0
        var parenDepth = 0
        var scopes: [BraceScope] = []
        var pending: PendingBraceHeader?

        for (index, line) in lines.enumerated() {
            let lineNumber = index + 1
            let topScope = scopes.last
            let inContainerScope = (topScope == nil && braceDepth == 0)
                || (topScope != nil && topScope!.allowsNestedDeclarations && braceDepth == topScope!.bodyBraceDepth)
            let parentNode = topScope?.node

            if !builder.isExhausted && parenDepth == 0 && inContainerScope {
                let insideTypeMemberContainer = topScope?.kind == .class || topScope?.kind == .interface

                if insideTypeMemberContainer {
                    if let ctor = regexMatch(tsClassMemberConstructorRegex, in: line),
                       let cap = captureGroup(ctor, index: 1, in: line)
                    {
                        finalizePending(&pending)
                        if let node = builder.emit(
                            name: cap.text,
                            kind: .constructor,
                            keywordLabel: "constructor",
                            line: lineNumber,
                            column: cap.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(
                                node: node,
                                expectedDepth: braceDepth,
                                allowsNestedDeclarations: false,
                                kind: .constructor
                            )
                        }
                    } else if let method = regexMatch(tsClassMethodRegex, in: line),
                              let cap = captureGroup(method, index: 2, in: line),
                              !tsControlFlowKeywords.contains(cap.text)
                    {
                        finalizePending(&pending)
                        let accessor = captureGroup(method, index: 1, in: line)?.text
                        if let node = builder.emit(
                            name: cap.text,
                            kind: .method,
                            keywordLabel: accessor ?? "method",
                            line: lineNumber,
                            column: cap.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(
                                node: node,
                                expectedDepth: braceDepth,
                                allowsNestedDeclarations: false,
                                kind: .method
                            )
                        }
                    } else if let prop = regexMatch(tsClassPropertyRegex, in: line),
                              let cap = captureGroup(prop, index: 1, in: line),
                              !tsControlFlowKeywords.contains(cap.text)
                    {
                        let nameRange = prop.range(at: 1)
                        let afterEquals = substringAfterDeclarationEquals(
                            in: line,
                            afterUTF16Offset: nameRange.location + nameRange.length
                        )
                        if isArrowOrFunctionExpressionStart(afterEquals, inLines: lines, startLineIndex: index) {
                            finalizePending(&pending)
                            let hasBraceBody = arrowOrFunctionOpensBraceBody(
                                afterEquals,
                                inLines: lines,
                                startLineIndex: index
                            )
                            if let node = builder.emit(
                                name: cap.text,
                                kind: .method,
                                keywordLabel: "method",
                                line: lineNumber,
                                column: cap.column,
                                endLine: hasBraceBody ? nil : lineNumber,
                                parent: parentNode
                            ), hasBraceBody {
                                pending = PendingBraceHeader(
                                    node: node,
                                    expectedDepth: braceDepth,
                                    allowsNestedDeclarations: false,
                                    kind: .method
                                )
                            }
                        } else {
                            finalizePending(&pending)
                            builder.emit(
                                name: cap.text,
                                kind: .property,
                                keywordLabel: "property",
                                line: lineNumber,
                                column: cap.column,
                                endLine: lineNumber,
                                parent: parentNode
                            )
                        }
                    }
                } else {
                    if let match = regexMatch(tsTypeAliasRegex, in: line),
                       let cap = captureGroup(match, index: 1, in: line)
                    {
                        finalizePending(&pending)
                        builder.emit(
                            name: cap.text,
                            kind: .typeAlias,
                            keywordLabel: "type",
                            line: lineNumber,
                            column: cap.column,
                            endLine: lineNumber,
                            parent: parentNode
                        )
                    } else if let match = regexMatch(tsInterfaceRegex, in: line),
                              let cap = captureGroup(match, index: 1, in: line)
                    {
                        finalizePending(&pending)
                        if let node = builder.emit(
                            name: cap.text,
                            kind: .interface,
                            keywordLabel: "interface",
                            line: lineNumber,
                            column: cap.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(
                                node: node,
                                expectedDepth: braceDepth,
                                allowsNestedDeclarations: true,
                                kind: .interface
                            )
                        }
                    } else if let match = regexMatch(tsClassRegex, in: line) {
                        finalizePending(&pending)
                        let cap = captureGroup(match, index: 1, in: line)
                        let name = cap?.text ?? "default"
                        let col = cap?.column ?? firstNonWhitespaceColumn(in: line)
                        if let node = builder.emit(
                            name: name,
                            kind: .class,
                            keywordLabel: "class",
                            line: lineNumber,
                            column: col,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(
                                node: node,
                                expectedDepth: braceDepth,
                                allowsNestedDeclarations: true,
                                kind: .class
                            )
                        }
                    } else if let match = regexMatch(tsEnumRegex, in: line),
                              let cap = captureGroup(match, index: 1, in: line)
                    {
                        finalizePending(&pending)
                        if let node = builder.emit(
                            name: cap.text,
                            kind: .enum,
                            keywordLabel: "enum",
                            line: lineNumber,
                            column: cap.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(
                                node: node,
                                expectedDepth: braceDepth,
                                allowsNestedDeclarations: false,
                                kind: .enum
                            )
                        }
                    } else if let match = regexMatch(tsNamespaceRegex, in: line),
                              let kw = captureGroup(match, index: 1, in: line),
                              let cap = captureGroup(match, index: 2, in: line)
                    {
                        finalizePending(&pending)
                        if let node = builder.emit(
                            name: cap.text,
                            kind: .module,
                            keywordLabel: kw.text,
                            line: lineNumber,
                            column: cap.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(
                                node: node,
                                expectedDepth: braceDepth,
                                allowsNestedDeclarations: true,
                                kind: .module
                            )
                        }
                    } else if let match = regexMatch(tsFunctionRegex, in: line) {
                        finalizePending(&pending)
                        let cap = captureGroup(match, index: 1, in: line)
                        let name = cap?.text ?? "default"
                        let col = cap?.column ?? firstNonWhitespaceColumn(in: line)
                        if let node = builder.emit(
                            name: name,
                            kind: .function,
                            keywordLabel: "function",
                            line: lineNumber,
                            column: col,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(
                                node: node,
                                expectedDepth: braceDepth,
                                allowsNestedDeclarations: false,
                                kind: .function
                            )
                        }
                    } else if let match = regexMatch(tsVarDeclPrefixRegex, in: line),
                              let kw = captureGroup(match, index: 1, in: line),
                              let cap = captureGroup(match, index: 2, in: line),
                              let afterEquals = substringAfterDeclarationEquals(in: line, afterUTF16Offset: match.range.location + match.range.length),
                              isArrowOrFunctionExpressionStart(afterEquals, inLines: lines, startLineIndex: index)
                    {
                        finalizePending(&pending)
                        let hasBraceBody = arrowOrFunctionOpensBraceBody(
                            afterEquals,
                            inLines: lines,
                            startLineIndex: index
                        )
                        if let node = builder.emit(
                            name: cap.text,
                            kind: .function,
                            keywordLabel: kw.text,
                            line: lineNumber,
                            column: cap.column,
                            endLine: hasBraceBody ? nil : lineNumber,
                            parent: parentNode
                        ), hasBraceBody {
                            pending = PendingBraceHeader(
                                node: node,
                                expectedDepth: braceDepth,
                                allowsNestedDeclarations: false,
                                kind: .function
                            )
                        }
                    }
                }
            }

            var bDelta = 0
            var pDelta = 0
            var kDelta = 0
            countDelimiters(in: line, braceDelta: &bDelta, parenDelta: &pDelta, bracketDelta: &kDelta)
            parenDepth = max(0, parenDepth + pDelta)
            applyBraceTransitions(in: line, lineNumber: lineNumber, braceDepth: &braceDepth, scopes: &scopes, pending: &pending)
        }

        flushAllScopes(&scopes, pending: &pending, eofLine: lines.count)
    }

    private static func arrowOrFunctionOpensBraceBody(
        _ rhs: String?,
        inLines lines: [String],
        startLineIndex: Int
    ) -> Bool {
        guard let rhs else { return false }
        var trimmed = trimWhitespace(rhs)
        if trimmed.hasPrefix("async ") || trimmed.hasPrefix("async\t") {
            trimmed = trimWhitespace(String(trimmed.dropFirst(5)))
        }
        if trimmed.hasPrefix("function") {
            let rest = trimmed.dropFirst("function".count)
            if rest.isEmpty || rest.first == "(" || rest.first == "*" || rest.first?.isWhitespace == true {
                return true
            }
        }

        // Find the `=>` at balanced delimiter depth on `startLineIndex` (or lookahead lines),
        // then check whether `{` immediately follows `=>` on that line or the next non-empty line.
        let maxLookahead = min(lines.count - 1, startLineIndex + 12)
        var combined = trimmed
        var lineCursor = startLineIndex

        while true {
            if let afterArrow = substringAfterTopLevelArrow(in: combined) {
                let afterTrimmed = trimWhitespace(afterArrow)
                if !afterTrimmed.isEmpty {
                    return afterTrimmed.hasPrefix("{")
                }
                var nextIdx = lineCursor + 1
                while nextIdx <= maxLookahead {
                    let nextTrimmed = trimWhitespace(lines[nextIdx])
                    if !nextTrimmed.isEmpty {
                        return nextTrimmed.hasPrefix("{")
                    }
                    nextIdx += 1
                }
                return false
            }
            lineCursor += 1
            guard lineCursor <= maxLookahead else { return false }
            combined += " " + lines[lineCursor]
        }
    }

    private static func substringAfterTopLevelArrow(in text: String) -> String? {
        let units = Array(text.utf16)
        var paren = 0
        var bracket = 0
        var brace = 0
        var i = 0
        while i + 1 < units.count {
            let u = units[i]
            switch u {
            case 40: paren += 1
            case 41: paren = max(0, paren - 1)
            case 91: bracket += 1
            case 93: bracket = max(0, bracket - 1)
            case 123: brace += 1
            case 125: brace = max(0, brace - 1)
            case 61: // '='
                if units[i + 1] == 62 && paren == 0 && bracket == 0 && brace == 0 {
                    let rest = Array(units[(i + 2)...])
                    return String(utf16CodeUnits: rest, count: rest.count)
                }
            default:
                break
            }
            i += 1
        }
        return nil
    }

    private static func substringAfterDeclarationEquals(in line: String, afterUTF16Offset offset: Int) -> String? {
        let nsLine = line as NSString
        guard offset <= nsLine.length else { return nil }
        let tail = nsLine.substring(from: offset)
        // Skip optional type annotation `: Type` at top-level delimiter depth before `=`
        var angleDepth = 0
        var parenDepth = 0
        var braceDepth = 0
        var bracketDepth = 0
        let units = Array(tail.utf16)
        var i = 0
        while i < units.count {
            let u = units[i]
            switch u {
            case 40: parenDepth += 1
            case 41: parenDepth = max(0, parenDepth - 1)
            case 91: bracketDepth += 1
            case 93: bracketDepth = max(0, bracketDepth - 1)
            case 123: braceDepth += 1
            case 125: braceDepth = max(0, braceDepth - 1)
            case 60: angleDepth += 1
            case 62:
                // Ignore `=>` inside type annotations like `type Fn = (x: number) => void`
                if i > 0 && units[i - 1] == 61 {
                    break
                }
                angleDepth = max(0, angleDepth - 1)
            case 61: // '='
                if parenDepth == 0 && bracketDepth == 0 && braceDepth == 0 && angleDepth == 0 {
                    // Skip `=>` inside type annotations (e.g. `: (ev: Event) => void = (ev) =>`)
                    if i + 1 < units.count && units[i + 1] == 62 {
                        i += 2
                        continue
                    }
                    // Reject `==`
                    if i + 1 < units.count && units[i + 1] == 61 {
                        return nil
                    }
                    let restUnits = Array(units[(i + 1)...])
                    return String(utf16CodeUnits: restUnits, count: restUnits.count)
                }
            default:
                break
            }
            i += 1
        }
        return nil
    }

    private static func isArrowOrFunctionExpressionStart(
        _ rhs: String?,
        inLines lines: [String],
        startLineIndex: Int
    ) -> Bool {
        guard let rhs else { return false }
        var trimmed = trimWhitespace(rhs)
        if trimmed.hasPrefix("async ") || trimmed.hasPrefix("async\t") {
            trimmed = trimWhitespace(String(trimmed.dropFirst(5)))
        }
        if trimmed.hasPrefix("function") {
            let rest = trimmed.dropFirst("function".count)
            if rest.isEmpty || rest.first == "(" || rest.first == "*" || rest.first?.isWhitespace == true {
                return true
            }
        }
        // Single unparenthesized parameter arrow: `x => ...`
        if let first = trimmed.unicodeScalars.first, isIdentifierStart(first) {
            var idx = trimmed.startIndex
            while idx < trimmed.endIndex, let scalar = trimmed[idx].unicodeScalars.first, isIdentifierContinue(scalar) {
                idx = trimmed.index(after: idx)
            }
            let afterIdent = trimWhitespace(String(trimmed[idx...]))
            if afterIdent.hasPrefix("=>") {
                return true
            }
            return false
        }
        // Parenthesized parameter list: `( ... ) [: ReturnType] =>` (can span multiple lines)
        guard trimmed.hasPrefix("(") || trimmed.hasPrefix("<") else { return false }
        var combined = trimmed
        let maxLookahead = min(lines.count - 1, startLineIndex + 12)
        var nextLine = startLineIndex + 1
        while true {
            if let matchesArrow = checkParenthesizedArrow(combined) {
                return matchesArrow
            }
            guard nextLine <= maxLookahead else { return false }
            combined += " " + lines[nextLine]
            nextLine += 1
        }
    }

    private static func checkParenthesizedArrow(_ text: String) -> Bool? {
        let units = Array(text.utf16)
        var i = 0
        // Optional generic type parameters `<T, U>` before `(`
        if i < units.count && units[i] == 60 {
            var angle = 0
            while i < units.count {
                if units[i] == 60 { angle += 1 }
                else if units[i] == 62 {
                    angle -= 1
                    if angle == 0 {
                        i += 1
                        break
                    }
                }
                i += 1
            }
            if angle > 0 { return nil }
            while i < units.count && (units[i] == 32 || units[i] == 9) { i += 1 }
        }
        guard i < units.count && units[i] == 40 /* ( */ else { return false }
        var paren = 0
        while i < units.count {
            if units[i] == 40 { paren += 1 }
            else if units[i] == 41 {
                paren -= 1
                if paren == 0 {
                    i += 1
                    break
                }
            }
            i += 1
        }
        if paren > 0 { return nil }
        while i < units.count && (units[i] == 32 || units[i] == 9) { i += 1 }
        if i == units.count { return nil }
        // Immediately after `)` (skipping whitespace), an arrow function must have `=>` or `:` (return type).
        let isArrowToken = units[i] == 61 && i + 1 < units.count && units[i + 1] == 62
        if isArrowToken { return true }
        guard units[i] == 58 /* : */ else { return false }

        // After `:`, scan return type annotation for `=>`.
        var brace = 0
        var bracket = 0
        var angle = 0
        while i < units.count {
            let u = units[i]
            if u == 61 && i + 1 < units.count && units[i + 1] == 62 && paren == 0 && brace == 0 && bracket == 0 && angle == 0 {
                return true
            }
            if u == 59 /* ; */ { return false }
            if u == 123 { brace += 1 }
            else if u == 125 { brace = max(0, brace - 1) }
            else if u == 91 { bracket += 1 }
            else if u == 93 { bracket = max(0, bracket - 1) }
            else if u == 60 { angle += 1 }
            else if u == 62 { angle = max(0, angle - 1) }
            else if u == 40 { paren += 1 }
            else if u == 41 { paren = max(0, paren - 1) }
            i += 1
        }
        return nil
    }

    // MARK: - Swift

    private static let swiftModifiers: Set<String> = [
        "public", "private", "fileprivate", "internal", "package", "open",
        "final", "static", "override", "mutating", "nonmutating",
        "convenience", "required", "lazy", "weak", "unowned",
        "nonisolated", "distributed", "indirect", "async", "optional",
        "dynamic", "prefix", "infix", "postfix", "consuming", "borrowing",
    ]

    private static func extractSwift(masked: String, builder: OutlineBuilder) {
        let lines = splitLines(masked)
        var braceDepth = 0
        var parenDepth = 0
        var scopes: [BraceScope] = []
        var pending: PendingBraceHeader?

        for (index, line) in lines.enumerated() {
            let lineNumber = index + 1
            let topScope = scopes.last
            let inContainerScope = (topScope == nil && braceDepth == 0)
                || (topScope != nil && topScope!.allowsNestedDeclarations && braceDepth == topScope!.bodyBraceDepth)
            let parentNode = topScope?.node

            if !builder.isExhausted && parenDepth == 0 && inContainerScope {
                if let decl = parseSwiftDeclaration(line: line) {
                    finalizePending(&pending)
                    let isInsideType = topScope != nil
                    switch decl.keyword {
                    case "class":
                        if let node = builder.emit(
                            name: decl.name,
                            kind: .class,
                            keywordLabel: "class",
                            line: lineNumber,
                            column: decl.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: true, kind: .class)
                        }
                    case "struct":
                        if let node = builder.emit(
                            name: decl.name,
                            kind: .struct,
                            keywordLabel: "struct",
                            line: lineNumber,
                            column: decl.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: true, kind: .struct)
                        }
                    case "enum":
                        if let node = builder.emit(
                            name: decl.name,
                            kind: .enum,
                            keywordLabel: "enum",
                            line: lineNumber,
                            column: decl.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: true, kind: .enum)
                        }
                    case "actor":
                        if let node = builder.emit(
                            name: decl.name,
                            kind: .actor,
                            keywordLabel: "actor",
                            line: lineNumber,
                            column: decl.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: true, kind: .actor)
                        }
                    case "protocol":
                        if let node = builder.emit(
                            name: decl.name,
                            kind: .protocol,
                            keywordLabel: "protocol",
                            line: lineNumber,
                            column: decl.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: true, kind: .protocol)
                        }
                    case "extension":
                        if let node = builder.emit(
                            name: decl.name,
                            kind: .extension,
                            keywordLabel: "extension",
                            line: lineNumber,
                            column: decl.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: true, kind: .extension)
                        }
                    case "typealias":
                        builder.emit(
                            name: decl.name,
                            kind: .typeAlias,
                            keywordLabel: "typealias",
                            line: lineNumber,
                            column: decl.column,
                            endLine: lineNumber,
                            parent: parentNode
                        )
                    case "func":
                        let kind: DocumentSymbolKind = isInsideType ? .method : .function
                        let insideProtocol = topScope?.kind == .protocol
                        if let node = builder.emit(
                            name: decl.name,
                            kind: kind,
                            keywordLabel: "func",
                            line: lineNumber,
                            column: decl.column,
                            endLine: insideProtocol ? lineNumber : nil,
                            parent: parentNode
                        ), !insideProtocol {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: false, kind: kind)
                        }
                    case "init":
                        let insideProtocol = topScope?.kind == .protocol
                        if let node = builder.emit(
                            name: decl.name,
                            kind: .constructor,
                            keywordLabel: "init",
                            line: lineNumber,
                            column: decl.column,
                            endLine: insideProtocol ? lineNumber : nil,
                            parent: parentNode
                        ), !insideProtocol {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: false, kind: .constructor)
                        }
                    case "let", "var":
                        let kind: DocumentSymbolKind = isInsideType ? .property : (decl.keyword == "let" ? .constant : .variable)
                        if let node = builder.emit(
                            name: decl.name,
                            kind: kind,
                            keywordLabel: decl.keyword,
                            line: lineNumber,
                            column: decl.column,
                            endLine: lineNumber,
                            parent: parentNode
                        ) {
                            // If a computed property / observer opens `{ ... }`, track its scope so inner `let`/`var` are ignored.
                            if decl.keyword == "var" && lineContainsBraceAfterIndex(line, fromColumn: decl.column) {
                                pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: false, kind: kind)
                            }
                        }
                    default:
                        break
                    }
                }
            }

            var bDelta = 0
            var pDelta = 0
            var kDelta = 0
            countDelimiters(in: line, braceDelta: &bDelta, parenDelta: &pDelta, bracketDelta: &kDelta)
            parenDepth = max(0, parenDepth + pDelta)
            applyBraceTransitions(in: line, lineNumber: lineNumber, braceDepth: &braceDepth, scopes: &scopes, pending: &pending)
        }

        flushAllScopes(&scopes, pending: &pending, eofLine: lines.count)
    }

    private static func parseSwiftDeclaration(line: String) -> (keyword: String, name: String, column: Int)? {
        let units = Array(line.utf16)
        let count = units.count
        var i = 0

        func skipWhitespace() {
            while i < count && (units[i] == 32 || units[i] == 9) { i += 1 }
        }

        // Skip attributes (`@MainActor`, `@available(...)`) and modifiers (`public`, `private(set)`, `class func`)
        while i < count {
            skipWhitespace()
            guard i < count else { return nil }
            if units[i] == 64 /* @ */ {
                i += 1
                while i < count && isASCIIIdentifierUTF16(units[i]) { i += 1 }
                skipWhitespace()
                if i < count && units[i] == 40 /* ( */ {
                    var p = 0
                    while i < count {
                        if units[i] == 40 { p += 1 }
                        else if units[i] == 41 {
                            p -= 1
                            i += 1
                            if p == 0 { break }
                            continue
                        }
                        i += 1
                    }
                }
                continue
            }
            guard let (word, wordStart) = readWord(units, from: i) else { return nil }
            if swiftModifiers.contains(word) {
                i = wordStart + word.utf16.count
                // Skip `(set)` after `private(set)` etc.
                if i < count && units[i] == 40 {
                    while i < count && units[i] != 41 { i += 1 }
                    if i < count { i += 1 }
                }
                continue
            }
            if word == "class" {
                let saved = i
                i = wordStart + word.utf16.count
                skipWhitespace()
                if let (nextWord, _) = readWord(units, from: i),
                   nextWord == "func" || nextWord == "var" || nextWord == "let" || nextWord == "subscript"
                {
                    continue
                }
                i = saved
            }

            switch word {
            case "class", "struct", "enum", "actor", "protocol", "typealias":
                i = wordStart + word.utf16.count
                skipWhitespace()
                guard let (name, nameStart) = readSwiftIdentifier(units, from: i) else { return nil }
                return (word, name, oneIndexedColumn(ofUTF16Offset: nameStart))
            case "extension":
                i = wordStart + word.utf16.count
                skipWhitespace()
                guard let (name, nameStart) = readDottedIdentifier(units, from: i) else { return nil }
                return (word, name, oneIndexedColumn(ofUTF16Offset: nameStart))
            case "func":
                i = wordStart + word.utf16.count
                skipWhitespace()
                if let (name, nameStart) = readSwiftIdentifier(units, from: i) {
                    return ("func", name, oneIndexedColumn(ofUTF16Offset: nameStart))
                }
                if let (op, opStart) = readSwiftOperator(units, from: i) {
                    return ("func", op, oneIndexedColumn(ofUTF16Offset: opStart))
                }
                return nil
            case "init":
                let afterInit = wordStart + 4
                var initName = "init"
                if afterInit < count && (units[afterInit] == 63 /* ? */ || units[afterInit] == 33 /* ! */) {
                    initName.append(units[afterInit] == 63 ? "?" : "!")
                }
                let nextIdx = wordStart + initName.utf16.count
                // Must be followed by whitespace, `(`, or `<`
                guard nextIdx < count && (units[nextIdx] == 40 || units[nextIdx] == 60 || units[nextIdx] == 32 || units[nextIdx] == 9) else {
                    return nil
                }
                return ("init", initName, oneIndexedColumn(ofUTF16Offset: wordStart))
            case "let", "var":
                i = wordStart + word.utf16.count
                skipWhitespace()
                guard let (name, nameStart) = readSwiftIdentifier(units, from: i) else { return nil }
                return (word, name, oneIndexedColumn(ofUTF16Offset: nameStart))
            default:
                return nil
            }
        }
        return nil
    }

    private static func lineContainsBraceAfterIndex(_ line: String, fromColumn col: Int) -> Bool {
        let units = Array(line.utf16)
        let start = max(0, col - 1)
        guard start < units.count else { return false }
        return units[start...].contains(123)
    }

    // MARK: - Rust

    private static let rustModifiers: Set<String> = [
        "pub", "async", "unsafe", "extern", "default",
    ]

    private static func extractRust(masked: String, builder: OutlineBuilder) {
        let lines = splitLines(masked)
        var braceDepth = 0
        var parenDepth = 0
        var scopes: [BraceScope] = []
        var pending: PendingBraceHeader?

        for (index, line) in lines.enumerated() {
            let lineNumber = index + 1
            let topScope = scopes.last
            let inContainerScope = (topScope == nil && braceDepth == 0)
                || (topScope != nil && topScope!.allowsNestedDeclarations && braceDepth == topScope!.bodyBraceDepth)
            let parentNode = topScope?.node

            if !builder.isExhausted && parenDepth == 0 && inContainerScope {
                let insideImplOrTrait = topScope?.kind == .extension || topScope?.kind == .trait
                if let decl = parseRustDeclaration(line: line, insideImplOrTrait: insideImplOrTrait) {
                    finalizePending(&pending)
                    switch decl.keyword {
                    case "mod":
                        if let node = builder.emit(
                            name: decl.name,
                            kind: .module,
                            keywordLabel: "mod",
                            line: lineNumber,
                            column: decl.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: true, kind: .module)
                        }
                    case "struct":
                        if let node = builder.emit(
                            name: decl.name,
                            kind: .struct,
                            keywordLabel: "struct",
                            line: lineNumber,
                            column: decl.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: false, kind: .struct)
                        }
                    case "enum":
                        if let node = builder.emit(
                            name: decl.name,
                            kind: .enum,
                            keywordLabel: "enum",
                            line: lineNumber,
                            column: decl.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: false, kind: .enum)
                        }
                    case "trait":
                        if let node = builder.emit(
                            name: decl.name,
                            kind: .trait,
                            keywordLabel: "trait",
                            line: lineNumber,
                            column: decl.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: true, kind: .trait)
                        }
                    case "type":
                        builder.emit(
                            name: decl.name,
                            kind: .typeAlias,
                            keywordLabel: "type",
                            line: lineNumber,
                            column: decl.column,
                            endLine: lineNumber,
                            parent: parentNode
                        )
                    case "impl":
                        if let node = builder.emit(
                            name: decl.name,
                            kind: .extension,
                            keywordLabel: "impl",
                            line: lineNumber,
                            column: decl.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: true, kind: .extension)
                        }
                    case "fn":
                        let kind: DocumentSymbolKind = insideImplOrTrait ? .method : .function
                        if let node = builder.emit(
                            name: decl.name,
                            kind: kind,
                            keywordLabel: "fn",
                            line: lineNumber,
                            column: decl.column,
                            parent: parentNode
                        ) {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: false, kind: kind)
                        }
                    case "const":
                        builder.emit(
                            name: decl.name,
                            kind: .constant,
                            keywordLabel: "const",
                            line: lineNumber,
                            column: decl.column,
                            endLine: lineNumber,
                            parent: parentNode
                        )
                    case "static":
                        builder.emit(
                            name: decl.name,
                            kind: .variable,
                            keywordLabel: "static",
                            line: lineNumber,
                            column: decl.column,
                            endLine: lineNumber,
                            parent: parentNode
                        )
                    default:
                        break
                    }
                }
            }

            var bDelta = 0
            var pDelta = 0
            var kDelta = 0
            countDelimiters(in: line, braceDelta: &bDelta, parenDelta: &pDelta, bracketDelta: &kDelta)
            parenDepth = max(0, parenDepth + pDelta)
            applyBraceTransitions(in: line, lineNumber: lineNumber, braceDepth: &braceDepth, scopes: &scopes, pending: &pending)
        }

        flushAllScopes(&scopes, pending: &pending, eofLine: lines.count)
    }

    private static func parseRustDeclaration(
        line: String,
        insideImplOrTrait: Bool
    ) -> (keyword: String, name: String, column: Int)? {
        let units = Array(line.utf16)
        let count = units.count
        var i = 0

        func skipWhitespace() {
            while i < count && (units[i] == 32 || units[i] == 9) { i += 1 }
        }

        while i < count {
            skipWhitespace()
            guard i < count else { return nil }
            // Skip inline attributes like `#[inline]`
            if units[i] == 35 /* # */ {
                var j = i + 1
                if j < count && units[j] == 33 { j += 1 }
                if j < count && units[j] == 91 /* [ */ {
                    var bracket = 0
                    while j < count {
                        if units[j] == 91 { bracket += 1 }
                        else if units[j] == 93 {
                            bracket -= 1
                            j += 1
                            if bracket == 0 { break }
                            continue
                        }
                        j += 1
                    }
                    i = j
                    continue
                }
                return nil
            }
            guard let (word, wordStart) = readWord(units, from: i) else { return nil }
            if rustModifiers.contains(word) {
                i = wordStart + word.utf16.count
                if word == "pub" {
                    skipWhitespace()
                    if i < count && units[i] == 40 /* (crate) / (super) */ {
                        var p = 0
                        while i < count {
                            if units[i] == 40 { p += 1 }
                            else if units[i] == 41 {
                                p -= 1
                                i += 1
                                if p == 0 { break }
                                continue
                            }
                            i += 1
                        }
                    }
                }
                continue
            }
            if word == "const" {
                let saved = i
                i = wordStart + 5
                skipWhitespace()
                if let (nextWord, _) = readWord(units, from: i), nextWord == "fn" || nextWord == "unsafe" {
                    continue
                }
                i = saved
            }

            if insideImplOrTrait {
                switch word {
                case "fn", "type", "const":
                    i = wordStart + word.utf16.count
                    skipWhitespace()
                    guard let (name, nameStart) = readWord(units, from: i) else { return nil }
                    return (word, name, oneIndexedColumn(ofUTF16Offset: nameStart))
                default:
                    return nil
                }
            }

            switch word {
            case "mod", "struct", "enum", "trait", "type", "fn", "const":
                i = wordStart + word.utf16.count
                skipWhitespace()
                guard let (name, nameStart) = readWord(units, from: i) else { return nil }
                return (word, name, oneIndexedColumn(ofUTF16Offset: nameStart))
            case "static":
                i = wordStart + word.utf16.count
                skipWhitespace()
                if let (maybeMut, mutStart) = readWord(units, from: i), maybeMut == "mut" {
                    i = mutStart + 3
                    skipWhitespace()
                }
                guard let (name, nameStart) = readWord(units, from: i) else { return nil }
                return ("static", name, oneIndexedColumn(ofUTF16Offset: nameStart))
            case "impl":
                i = wordStart + 4
                skipWhitespace()
                // Skip optional generic `<T>` after `impl`
                if i < count && units[i] == 60 {
                    var angle = 0
                    while i < count {
                        if units[i] == 60 { angle += 1 }
                        else if units[i] == 62 {
                            angle -= 1
                            i += 1
                            if angle == 0 { break }
                            continue
                        }
                        i += 1
                    }
                    skipWhitespace()
                }
                let headerStart = i
                // Read until `{` or `where`
                let tail = String(utf16CodeUnits: Array(units[headerStart...]), count: count - headerStart)
                var header = tail
                if let braceIdx = header.firstIndex(of: "{") {
                    header = String(header[..<braceIdx])
                }
                if let whereRange = header.range(of: #"\bwhere\b"#, options: .regularExpression) {
                    header = String(header[..<whereRange.lowerBound])
                }
                header = stripTopLevelGenerics(trimWhitespace(header))
                guard !header.isEmpty else { return nil }
                return ("impl", header, oneIndexedColumn(ofUTF16Offset: headerStart))
            default:
                return nil
            }
        }
        return nil
    }

    private static func stripTopLevelGenerics(_ text: String) -> String {
        var result = ""
        var angle = 0
        for ch in text {
            if ch == "<" {
                angle += 1
            } else if ch == ">" {
                angle = max(0, angle - 1)
            } else if angle == 0 {
                result.append(ch)
            }
        }
        return result.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Python

    private static let pyClassRegex = compileRegex(#"^\s*class\s+([A-Za-z_][A-Za-z0-9_]*)\b"#)
    private static let pyDefRegex = compileRegex(#"^\s*(?:(async)\s+)?def\s+([A-Za-z_][A-Za-z0-9_]*)\s*\("#)
    private static let pyTopLevelConstRegex = compileRegex(#"^([A-Z][A-Z0-9_]+)\s*(?::[^=]+)?=\s*(?!=)"#)

    private struct PythonIndentScope {
        let indent: Int
        let node: SymbolNode
        let kind: DocumentSymbolKind
    }

    private static func extractPython(masked: String, builder: OutlineBuilder) {
        let lines = splitLines(masked)
        var stack: [PythonIndentScope] = []
        var delimDepth = 0
        var lastNonEmptyLine = 0

        for (index, line) in lines.enumerated() {
            let lineNumber = index + 1
            let trimmed = trimWhitespace(line)
            if trimmed.isEmpty {
                continue
            }

            let prevDelimDepth = delimDepth
            var bDelta = 0
            var pDelta = 0
            var kDelta = 0
            countDelimiters(in: line, braceDelta: &bDelta, parenDelta: &pDelta, bracketDelta: &kDelta)
            delimDepth = max(0, delimDepth + bDelta + pDelta + kDelta)

            let indent = leadingIndentWidth(line)

            if prevDelimDepth == 0 {
                while let top = stack.last, indent <= top.indent {
                    top.node.endLine = max(top.node.line, lastNonEmptyLine)
                    stack.removeLast()
                }

                if !builder.isExhausted {
                    let parentScope = stack.last
                    if let match = regexMatch(pyClassRegex, in: line),
                       let cap = captureGroup(match, index: 1, in: line)
                    {
                        if let node = builder.emit(
                            name: cap.text,
                            kind: .class,
                            keywordLabel: "class",
                            line: lineNumber,
                            column: cap.column,
                            parent: parentScope?.node
                        ) {
                            stack.append(PythonIndentScope(indent: indent, node: node, kind: .class))
                        }
                    } else if let match = regexMatch(pyDefRegex, in: line),
                              let cap = captureGroup(match, index: 2, in: line)
                    {
                        let isAsync = captureGroup(match, index: 1, in: line) != nil
                        let inClass = parentScope?.kind == .class
                        let kind: DocumentSymbolKind
                        if inClass && cap.text == "__init__" {
                            kind = .constructor
                        } else if inClass {
                            kind = .method
                        } else {
                            kind = .function
                        }
                        if let node = builder.emit(
                            name: cap.text,
                            kind: kind,
                            keywordLabel: isAsync ? "async def" : "def",
                            line: lineNumber,
                            column: cap.column,
                            parent: parentScope?.node
                        ) {
                            stack.append(PythonIndentScope(indent: indent, node: node, kind: kind))
                        }
                    } else if stack.isEmpty,
                              indent == 0,
                              let match = regexMatch(pyTopLevelConstRegex, in: line),
                              let cap = captureGroup(match, index: 1, in: line)
                    {
                        builder.emit(
                            name: cap.text,
                            kind: .constant,
                            keywordLabel: "const",
                            line: lineNumber,
                            column: cap.column,
                            endLine: lineNumber,
                            parent: nil
                        )
                    }
                }
            }

            lastNonEmptyLine = lineNumber
        }

        while let top = stack.popLast() {
            top.node.endLine = max(top.node.line, lastNonEmptyLine)
        }
    }

    // MARK: - Go

    private static let goTypeStructOrInterfaceRegex = compileRegex(
        #"^\s*type\s+([A-Za-z_][A-Za-z0-9_]*)\s+(struct|interface)\b"#
    )
    private static let goTypeAliasRegex = compileRegex(
        #"^\s*type\s+([A-Za-z_][A-Za-z0-9_]*)\b(?!\s*\()"#
    )
    private static let goTypeBlockStartRegex = compileRegex(#"^\s*type\s*\(\s*$"#)
    private static let goBlockEntryTypeStructOrInterfaceRegex = compileRegex(
        #"^\s*([A-Za-z_][A-Za-z0-9_]*)\s+(struct|interface)\b"#
    )
    private static let goMethodRegex = compileRegex(
        #"^\s*func\s*\(\s*([^)]+)\)\s*([A-Za-z_][A-Za-z0-9_]*)\s*(?:\[[^\]]*\])?\s*\("#
    )
    private static let goFunctionRegex = compileRegex(
        #"^\s*func\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:\[[^\]]*\])?\s*\("#
    )
    private static let goConstOrVarBlockStartRegex = compileRegex(#"^\s*(const|var)\s*\(\s*$"#)
    private static let goConstOrVarSingleRegex = compileRegex(
        #"^\s*(const|var)\s+([A-Za-z_][A-Za-z0-9_]*)\b"#
    )
    private static let goBlockIdentRegex = compileRegex(#"^\s*([A-Za-z_][A-Za-z0-9_]*)\b"#)

    private enum GoParenGroupKind {
        case none
        case typeGroup
        case constGroup
        case varGroup
    }

    private static func extractGo(masked: String, builder: OutlineBuilder) {
        let lines = splitLines(masked)
        var braceDepth = 0
        var parenDepth = 0
        var scopes: [BraceScope] = []
        var pending: PendingBraceHeader?
        var activeParenGroup: GoParenGroupKind = .none

        for (index, line) in lines.enumerated() {
            let lineNumber = index + 1
            let topScope = scopes.last

            if !builder.isExhausted && braceDepth == 0 && topScope == nil {
                if parenDepth == 0 {
                    if regexMatch(goTypeBlockStartRegex, in: line) != nil {
                        activeParenGroup = .typeGroup
                    } else if let groupMatch = regexMatch(goConstOrVarBlockStartRegex, in: line),
                              let kw = captureGroup(groupMatch, index: 1, in: line)
                    {
                        activeParenGroup = (kw.text == "const") ? .constGroup : .varGroup
                    } else if let match = regexMatch(goTypeStructOrInterfaceRegex, in: line),
                              let nameCap = captureGroup(match, index: 1, in: line),
                              let kindCap = captureGroup(match, index: 2, in: line)
                    {
                        finalizePending(&pending)
                        let kind: DocumentSymbolKind = (kindCap.text == "struct") ? .struct : .interface
                        if let node = builder.emit(
                            name: nameCap.text,
                            kind: kind,
                            keywordLabel: kindCap.text,
                            line: lineNumber,
                            column: nameCap.column
                        ) {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: false, kind: kind)
                        }
                    } else if let match = regexMatch(goTypeAliasRegex, in: line),
                              let nameCap = captureGroup(match, index: 1, in: line)
                    {
                        finalizePending(&pending)
                        builder.emit(
                            name: nameCap.text,
                            kind: .typeAlias,
                            keywordLabel: "type",
                            line: lineNumber,
                            column: nameCap.column,
                            endLine: lineNumber
                        )
                    } else if let match = regexMatch(goMethodRegex, in: line),
                              let recvCap = captureGroup(match, index: 1, in: line),
                              let nameCap = captureGroup(match, index: 2, in: line)
                    {
                        finalizePending(&pending)
                        let receiverType = formatGoReceiverType(recvCap.text)
                        let fullName = receiverType.isEmpty ? nameCap.text : "(\(receiverType)).\(nameCap.text)"
                        if let node = builder.emit(
                            name: fullName,
                            kind: .method,
                            keywordLabel: "func",
                            line: lineNumber,
                            column: nameCap.column
                        ) {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: false, kind: .method)
                        }
                    } else if let match = regexMatch(goFunctionRegex, in: line),
                              let nameCap = captureGroup(match, index: 1, in: line)
                    {
                        finalizePending(&pending)
                        if let node = builder.emit(
                            name: nameCap.text,
                            kind: .function,
                            keywordLabel: "func",
                            line: lineNumber,
                            column: nameCap.column
                        ) {
                            pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: false, kind: .function)
                        }
                    } else if let match = regexMatch(goConstOrVarSingleRegex, in: line),
                              let kw = captureGroup(match, index: 1, in: line),
                              let nameCap = captureGroup(match, index: 2, in: line),
                              nameCap.text != "_"
                    {
                        finalizePending(&pending)
                        let kind: DocumentSymbolKind = (kw.text == "const") ? .constant : .variable
                        builder.emit(
                            name: nameCap.text,
                            kind: kind,
                            keywordLabel: kw.text,
                            line: lineNumber,
                            column: nameCap.column,
                            endLine: lineNumber
                        )
                    }
                } else if parenDepth == 1 && activeParenGroup != .none {
                    let trimmed = trimWhitespace(line)
                    if !trimmed.isEmpty && !trimmed.hasPrefix(")") {
                        switch activeParenGroup {
                        case .typeGroup:
                            if let match = regexMatch(goBlockEntryTypeStructOrInterfaceRegex, in: line),
                               let nameCap = captureGroup(match, index: 1, in: line),
                               let kindCap = captureGroup(match, index: 2, in: line)
                            {
                                let kind: DocumentSymbolKind = (kindCap.text == "struct") ? .struct : .interface
                                if let node = builder.emit(
                                    name: nameCap.text,
                                    kind: kind,
                                    keywordLabel: kindCap.text,
                                    line: lineNumber,
                                    column: nameCap.column
                                ) {
                                    pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: false, kind: kind)
                                }
                            } else if let match = regexMatch(goBlockIdentRegex, in: line),
                                      let nameCap = captureGroup(match, index: 1, in: line),
                                      nameCap.text != "_"
                            {
                                builder.emit(
                                    name: nameCap.text,
                                    kind: .typeAlias,
                                    keywordLabel: "type",
                                    line: lineNumber,
                                    column: nameCap.column,
                                    endLine: lineNumber
                                )
                            }
                        case .constGroup:
                            if let match = regexMatch(goBlockIdentRegex, in: line),
                               let nameCap = captureGroup(match, index: 1, in: line),
                               nameCap.text != "_"
                            {
                                builder.emit(
                                    name: nameCap.text,
                                    kind: .constant,
                                    keywordLabel: "const",
                                    line: lineNumber,
                                    column: nameCap.column,
                                    endLine: lineNumber
                                )
                            }
                        case .varGroup:
                            if let match = regexMatch(goBlockIdentRegex, in: line),
                               let nameCap = captureGroup(match, index: 1, in: line),
                               nameCap.text != "_"
                            {
                                builder.emit(
                                    name: nameCap.text,
                                    kind: .variable,
                                    keywordLabel: "var",
                                    line: lineNumber,
                                    column: nameCap.column,
                                    endLine: lineNumber
                                )
                            }
                        case .none:
                            break
                        }
                    }
                }
            }

            var bDelta = 0
            var pDelta = 0
            var kDelta = 0
            countDelimiters(in: line, braceDelta: &bDelta, parenDelta: &pDelta, bracketDelta: &kDelta)
            parenDepth = max(0, parenDepth + pDelta)
            if parenDepth == 0 {
                activeParenGroup = .none
            }
            applyBraceTransitions(in: line, lineNumber: lineNumber, braceDepth: &braceDepth, scopes: &scopes, pending: &pending)
        }

        flushAllScopes(&scopes, pending: &pending, eofLine: lines.count)
    }

    private static func formatGoReceiverType(_ rawReceiver: String) -> String {
        let parts = rawReceiver.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !parts.isEmpty else { return "" }
        if parts.count > 1 {
            return parts.dropFirst().joined(separator: " ")
        }
        return parts[0]
    }

    // MARK: - Markdown

    private struct MarkdownHeadingScope {
        let level: Int
        let node: SymbolNode
    }

    private static func extractMarkdown(text: String, builder: OutlineBuilder) {
        let lines = splitLines(text)
        var stack: [MarkdownHeadingScope] = []
        var activeFence: (char: Character, length: Int)?

        for (index, line) in lines.enumerated() {
            let lineNumber = index + 1

            if let fence = activeFence {
                if isMarkdownClosingFence(line, char: fence.char, minLength: fence.length) {
                    activeFence = nil
                }
                continue
            }

            if let opened = parseMarkdownOpeningFence(line) {
                activeFence = opened
                continue
            }

            guard !builder.isExhausted else { continue }
            guard let heading = parseMarkdownATXHeading(line) else { continue }

            while let top = stack.last, top.level >= heading.level {
                top.node.endLine = max(top.node.line, lineNumber - 1)
                stack.removeLast()
            }

            let parent = stack.last?.node
            if let node = builder.emit(
                name: heading.text,
                kind: .heading,
                keywordLabel: String(repeating: "#", count: heading.level),
                line: lineNumber,
                column: heading.column,
                parent: parent
            ) {
                stack.append(MarkdownHeadingScope(level: heading.level, node: node))
            }
        }

        let totalLines = lines.count
        while let top = stack.popLast() {
            top.node.endLine = max(top.node.line, totalLines)
        }
    }

    private static func parseMarkdownOpeningFence(_ line: String) -> (char: Character, length: Int)? {
        let chars = Array(line)
        var idx = 0
        var spaces = 0
        while idx < chars.count && chars[idx] == " " && spaces < 3 {
            spaces += 1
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
        if fenceChar == "`" && rest.contains("`") {
            return nil
        }
        return (fenceChar, len)
    }

    private static func isMarkdownClosingFence(_ line: String, char: Character, minLength: Int) -> Bool {
        let chars = Array(line)
        var idx = 0
        var spaces = 0
        while idx < chars.count && chars[idx] == " " && spaces < 3 {
            spaces += 1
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

    private static func parseMarkdownATXHeading(_ line: String) -> (level: Int, text: String, column: Int)? {
        let chars = Array(line)
        var idx = 0
        var spaces = 0
        while idx < chars.count && chars[idx] == " " && spaces < 3 {
            spaces += 1
            idx += 1
        }
        let hashStart = idx
        var level = 0
        while idx < chars.count && chars[idx] == "#" {
            level += 1
            idx += 1
        }
        guard (1...6).contains(level) else { return nil }
        guard idx == chars.count || chars[idx] == " " || chars[idx] == "\t" else { return nil }

        var text = String(chars[idx...]).trimmingCharacters(in: .whitespaces)
        if let lastNonHash = text.lastIndex(where: { $0 != "#" }) {
            let suffixStart = text.index(after: lastNonHash)
            if suffixStart < text.endIndex && text[lastNonHash].isWhitespace {
                text = String(text[..<lastNonHash]).trimmingCharacters(in: .whitespaces)
            }
        } else if !text.isEmpty && text.allSatisfy({ $0 == "#" }) {
            text = ""
        }

        guard !text.isEmpty else { return nil }
        return (level, text, hashStart + 1)
    }

    // MARK: - JSON / JSONC

    private struct JSONContainer {
        enum Kind {
            case object
            case array
        }
        let kind: Kind
        let ownerNode: SymbolNode?
    }

    private static func extractJSON(original: String, builder: OutlineBuilder) {
        let nsOriginal = original as NSString
        let totalLength = nsOriginal.length
        guard totalLength > 0 else { return }

        let tokens = SyntaxLexicalScanner.scan(original, mode: .json)
        var maskedUnits = [UInt16](repeating: 0, count: totalLength)
        nsOriginal.getCharacters(&maskedUnits, range: NSRange(location: 0, length: totalLength))

        // Map token start offset -> property key token
        var keyTokenByStart: [Int: SyntaxLexicalToken] = [:]
        for token in tokens {
            switch token.kind {
            case .string, .comment:
                let s = max(0, token.range.location)
                let e = min(totalLength, token.range.upperBound)
                if s < e {
                    for idx in s..<e where maskedUnits[idx] != 10 {
                        maskedUnits[idx] = 32
                    }
                }
            case .jsonPropertyKey:
                keyTokenByStart[token.range.location] = token
            }
        }

        var lineNumber = 1
        var lineStartUTF16 = 0
        var objectDepth = 0
        var containers: [JSONContainer] = []
        var pendingOwnerNode: SymbolNode?
        var waitingForKeyValue = false

        var i = 0
        while i < totalLength {
            let u = maskedUnits[i]
            if u == 10 /* \n */ {
                lineNumber += 1
                lineStartUTF16 = i + 1
                i += 1
                continue
            }

            if let keyToken = keyTokenByStart[i] {
                let rawKey = nsOriginal.substring(with: keyToken.range.nsRange)
                let unquoted = unquoteJSONKey(rawKey)
                // Root `{` is objectDepth 1 -> keys directly inside root are depth 0 (level 1 of 4).
                let keyDepth = max(0, objectDepth - 1)
                let col = oneIndexedColumn(ofUTF16Offset: i - lineStartUTF16)
                let parentNode = containers.last(where: { $0.ownerNode != nil })?.ownerNode

                if !builder.isExhausted && keyDepth < maxStructuredConfigDepth {
                    pendingOwnerNode = builder.emit(
                        name: unquoted,
                        kind: .key,
                        keywordLabel: "key",
                        line: lineNumber,
                        column: col,
                        endLine: lineNumber,
                        parent: parentNode
                    )
                } else {
                    pendingOwnerNode = nil
                }
                waitingForKeyValue = true
                i = max(i + 1, keyToken.range.upperBound)
                continue
            }

            if u == 123 /* { */ {
                objectDepth += 1
                let owner = waitingForKeyValue ? pendingOwnerNode : nil
                containers.append(JSONContainer(kind: .object, ownerNode: owner))
                pendingOwnerNode = nil
                waitingForKeyValue = false
            } else if u == 125 /* } */ {
                objectDepth = max(0, objectDepth - 1)
                if let last = containers.popLast(), let owner = last.ownerNode {
                    owner.endLine = max(owner.line, lineNumber)
                }
                pendingOwnerNode = nil
                waitingForKeyValue = false
            } else if u == 91 /* [ */ {
                let owner = waitingForKeyValue ? pendingOwnerNode : nil
                containers.append(JSONContainer(kind: .array, ownerNode: owner))
                pendingOwnerNode = nil
                waitingForKeyValue = false
            } else if u == 93 /* ] */ {
                if let last = containers.popLast(), let owner = last.ownerNode {
                    owner.endLine = max(owner.line, lineNumber)
                }
                pendingOwnerNode = nil
                waitingForKeyValue = false
            } else if u == 44 /* , */ {
                pendingOwnerNode = nil
                waitingForKeyValue = false
            }
            i += 1
        }
    }

    private static func unquoteJSONKey(_ raw: String) -> String {
        guard raw.count >= 2, raw.first == "\"", raw.last == "\"" else { return raw }
        if let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(String.self, from: data)
        {
            return decoded
        }
        return String(raw.dropFirst().dropLast())
    }

    // MARK: - YAML

    private struct YAMLIndentScope {
        let indent: Int
        let node: SymbolNode
    }

    private static func extractYAML(original: String, masked: String, builder: OutlineBuilder) {
        let originalLines = splitLines(original)
        let maskedLines = splitLines(masked)
        let count = min(originalLines.count, maskedLines.count)

        var stack: [YAMLIndentScope] = []
        var blockScalarIndent: Int?
        var lastNonEmptyLine = 0

        for index in 0..<count {
            let lineNumber = index + 1
            let origLine = originalLines[index]
            let maskedLine = maskedLines[index]
            let maskedTrimmed = trimWhitespace(maskedLine)
            let origTrimmed = trimWhitespace(origLine)

            if origTrimmed.isEmpty || maskedTrimmed.isEmpty {
                continue
            }
            if maskedTrimmed == "---" || maskedTrimmed == "..." {
                continue
            }

            let baseIndent = leadingIndentWidth(origLine)
            if let scalarIndent = blockScalarIndent {
                if baseIndent > scalarIndent {
                    lastNonEmptyLine = lineNumber
                    continue
                }
                blockScalarIndent = nil
            }

            if let entry = parseYAMLKeyEntry(origLine: origLine, maskedLine: maskedLine) {
                while let top = stack.last, entry.indent <= top.indent {
                    top.node.endLine = max(top.node.line, lastNonEmptyLine)
                    stack.removeLast()
                }

                if entry.startsBlockScalar {
                    blockScalarIndent = baseIndent
                }

                if !builder.isExhausted && stack.count < maxStructuredConfigDepth {
                    if let node = builder.emit(
                        name: entry.key,
                        kind: .key,
                        keywordLabel: "key",
                        line: lineNumber,
                        column: entry.column,
                        endLine: lineNumber,
                        parent: stack.last?.node
                    ) {
                        stack.append(YAMLIndentScope(indent: entry.indent, node: node))
                    }
                }
            }

            lastNonEmptyLine = lineNumber
        }

        while let top = stack.popLast() {
            top.node.endLine = max(top.node.line, lastNonEmptyLine)
        }
    }

    private static func parseYAMLKeyEntry(
        origLine: String,
        maskedLine: String
    ) -> (key: String, indent: Int, column: Int, startsBlockScalar: Bool)? {
        let origUnits = Array(origLine.utf16)
        let maskedUnits = Array(maskedLine.utf16)
        guard origUnits.count == maskedUnits.count else { return nil }
        let count = origUnits.count

        var i = 0
        var indent = 0
        while i < count {
            if origUnits[i] == 32 {
                indent += 1
                i += 1
            } else if origUnits[i] == 9 {
                indent += 4
                i += 1
            } else {
                break
            }
        }
        guard i < count else { return nil }

        // Handle YAML sequence mapping entry (`- key: value`)
        if origUnits[i] == 45 /* - */ && (i + 1 >= count || origUnits[i + 1] == 32 || origUnits[i + 1] == 9) {
            i += 1
            indent += 1
            while i < count && (origUnits[i] == 32 || origUnits[i] == 9) {
                indent += (origUnits[i] == 9 ? 4 : 1)
                i += 1
            }
        }

        guard i < count else { return nil }
        let keyStart = i

        // Find colon separator on this line: if key is quoted, `maskedUnits` has spaces inside quotes,
        // so scan `origUnits` respecting quotes; otherwise scan `maskedUnits` for `:` followed by whitespace or EOL.
        var colonIndex: Int?
        if origUnits[keyStart] == 34 || origUnits[keyStart] == 39 {
            let quote = origUnits[keyStart]
            var j = keyStart + 1
            while j < count {
                if quote == 34 && origUnits[j] == 92 {
                    j += 2
                    continue
                }
                if origUnits[j] == quote {
                    if quote == 39 && j + 1 < count && origUnits[j + 1] == 39 {
                        j += 2
                        continue
                    }
                    j += 1
                    break
                }
                j += 1
            }
            while j < count && (origUnits[j] == 32 || origUnits[j] == 9) { j += 1 }
            if j < count && origUnits[j] == 58 /* : */ && (j + 1 == count || origUnits[j + 1] == 32 || origUnits[j + 1] == 9) {
                colonIndex = j
            }
        } else {
            var j = keyStart
            while j < count {
                if maskedUnits[j] == 58 /* : */ && (j + 1 == count || maskedUnits[j + 1] == 32 || maskedUnits[j + 1] == 9) {
                    colonIndex = j
                    break
                }
                j += 1
            }
        }

        guard let colon = colonIndex, colon > keyStart else { return nil }
        let rawKeySlice = Array(origUnits[keyStart..<colon])
        var keyText = trimWhitespace(String(utf16CodeUnits: rawKeySlice, count: rawKeySlice.count))
        if (keyText.hasPrefix("\"") && keyText.hasSuffix("\"") && keyText.count >= 2)
            || (keyText.hasPrefix("'") && keyText.hasSuffix("'") && keyText.count >= 2)
        {
            keyText = String(keyText.dropFirst().dropLast())
        }
        guard !keyText.isEmpty else { return nil }

        let afterColonUnits = Array(maskedUnits[(colon + 1)...])
        let afterColon = trimWhitespace(String(utf16CodeUnits: afterColonUnits, count: afterColonUnits.count))
        let startsBlockScalar = afterColon.hasPrefix("|") || afterColon.hasPrefix(">")

        return (keyText, indent, oneIndexedColumn(ofUTF16Offset: keyStart), startsBlockScalar)
    }

    // MARK: - TOML

    private struct TOMLSection {
        let path: [String]
        let node: SymbolNode
    }

    private static func extractTOML(original: String, masked: String, builder: OutlineBuilder) {
        let originalLines = splitLines(original)
        let maskedLines = splitLines(masked)
        let count = min(originalLines.count, maskedLines.count)

        var sectionStack: [TOMLSection] = []
        var bracketDepth = 0
        var braceDepth = 0

        for index in 0..<count {
            let lineNumber = index + 1
            let origLine = originalLines[index]
            let maskedLine = maskedLines[index]
            let prevStructuredDepth = bracketDepth + braceDepth

            var bDelta = 0
            var pDelta = 0
            var kDelta = 0
            countDelimiters(in: maskedLine, braceDelta: &bDelta, parenDelta: &pDelta, bracketDelta: &kDelta)
            braceDepth = max(0, braceDepth + bDelta)
            bracketDepth = max(0, bracketDepth + kDelta)

            guard prevStructuredDepth == 0 else { continue }
            let maskedTrimmed = trimWhitespace(maskedLine)
            guard !maskedTrimmed.isEmpty else { continue }

            if maskedTrimmed.hasPrefix("[[") && maskedTrimmed.hasSuffix("]]") {
                if let rawPath = extractTOMLSectionHeader(origLine: origLine, isArrayTable: true) {
                    let pathParts = splitTOMLDottedPath(rawPath.name)
                    while let last = sectionStack.last, !isStrictPrefix(last.path, of: pathParts) {
                        last.node.endLine = max(last.node.line, lineNumber - 1)
                        sectionStack.removeLast()
                    }
                    let parentSection = findTOMLAncestor(for: pathParts, in: sectionStack)
                    let depth = sectionStack.count
                    if !builder.isExhausted && depth < maxStructuredConfigDepth {
                        if let node = builder.emit(
                            name: rawPath.name,
                            kind: .module,
                            keywordLabel: "array",
                            line: lineNumber,
                            column: rawPath.column,
                            parent: parentSection?.node
                        ) {
                            let sec = TOMLSection(path: pathParts, node: node)
                            sectionStack.append(sec)
                        }
                    }
                }
            } else if maskedTrimmed.hasPrefix("[") && maskedTrimmed.hasSuffix("]") {
                if let rawPath = extractTOMLSectionHeader(origLine: origLine, isArrayTable: false) {
                    let pathParts = splitTOMLDottedPath(rawPath.name)
                    while let last = sectionStack.last, !isStrictPrefix(last.path, of: pathParts) {
                        last.node.endLine = max(last.node.line, lineNumber - 1)
                        sectionStack.removeLast()
                    }
                    let parentSection = findTOMLAncestor(for: pathParts, in: sectionStack)
                    let depth = sectionStack.count
                    if !builder.isExhausted && depth < maxStructuredConfigDepth {
                        if let node = builder.emit(
                            name: rawPath.name,
                            kind: .module,
                            keywordLabel: "table",
                            line: lineNumber,
                            column: rawPath.column,
                            parent: parentSection?.node
                        ) {
                            let sec = TOMLSection(path: pathParts, node: node)
                            sectionStack.append(sec)
                        }
                    }
                }
            } else if let eqOffset = maskedLine.firstIndex(of: "=") {
                let lhsMasked = trimWhitespace(String(maskedLine[..<eqOffset]))
                guard !lhsMasked.isEmpty else { continue }
                let origUnits = Array(origLine.utf16)
                let eqUTF16Offset = maskedLine.utf16.distance(from: maskedLine.startIndex, to: eqOffset)
                guard eqUTF16Offset <= origUnits.count else { continue }
                let rawKey = trimWhitespace(String(utf16CodeUnits: Array(origUnits[..<eqUTF16Offset]), count: eqUTF16Offset))
                let cleanKey = cleanTOMLKey(rawKey)
                guard !cleanKey.isEmpty else { continue }

                let col = firstNonWhitespaceColumn(in: origLine)
                let depth = sectionStack.count
                if !builder.isExhausted && depth < maxStructuredConfigDepth {
                    builder.emit(
                        name: cleanKey,
                        kind: .key,
                        keywordLabel: "key",
                        line: lineNumber,
                        column: col,
                        endLine: lineNumber,
                        parent: sectionStack.last?.node
                    )
                }
            }
        }

        let totalLines = count
        while let last = sectionStack.popLast() {
            last.node.endLine = max(last.node.line, totalLines)
        }
    }

    private static func extractTOMLSectionHeader(
        origLine: String,
        isArrayTable: Bool
    ) -> (name: String, column: Int)? {
        let trimmed = trimWhitespace(origLine)
        let prefixLen = isArrayTable ? 2 : 1
        let openDelim = isArrayTable ? "[[" : "["
        let closeDelim = isArrayTable ? "]]" : "]"
        guard let openRange = origLine.range(of: openDelim),
              let closeRange = trimmed.range(of: closeDelim, options: .backwards)
        else { return nil }
        let startInOrig = origLine.index(openRange.lowerBound, offsetBy: prefixLen)
        guard startInOrig < origLine.endIndex else { return nil }
        // Find matching close delimiter in origLine relative to startInOrig
        let col = oneIndexedColumn(ofUTF16Offset: origLine.utf16.distance(from: origLine.startIndex, to: openRange.lowerBound))
        guard let closeInOrig = origLine[startInOrig...].range(of: closeDelim) else {
            _ = closeRange
            return nil
        }
        let inner = trimWhitespace(String(origLine[startInOrig..<closeInOrig.lowerBound]))
        guard !inner.isEmpty else { return nil }
        return (inner, col)
    }

    private static func splitTOMLDottedPath(_ raw: String) -> [String] {
        raw.split(separator: ".").map { cleanTOMLKey(String($0)) }.filter { !$0.isEmpty }
    }

    private static func cleanTOMLKey(_ raw: String) -> String {
        let trimmed = trimWhitespace(raw)
        if (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") && trimmed.count >= 2)
            || (trimmed.hasPrefix("'") && trimmed.hasSuffix("'") && trimmed.count >= 2)
        {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func isStrictPrefix(_ prefix: [String], of path: [String]) -> Bool {
        guard prefix.count < path.count else { return false }
        return Array(path.prefix(prefix.count)) == prefix
    }

    private static func findTOMLAncestor(for path: [String], in stack: [TOMLSection]) -> TOMLSection? {
        stack.last(where: { isStrictPrefix($0.path, of: path) })
    }

    // MARK: - CSS / SCSS

    private static let cssVariableRegex = compileRegex(#"^\s*(--[A-Za-z0-9_-]+)\s*:"#)
    private static let cssMediaRegex = compileRegex(#"^\s*@media\b(.*)$"#)
    private static let cssKeyframesRegex = compileRegex(#"^\s*@(?:-[a-z]+-)?keyframes\s+([A-Za-z_][A-Za-z0-9_-]*)\b"#)

    private static func extractCSS(masked: String, builder: OutlineBuilder) {
        let lines = splitLines(masked)
        var braceDepth = 0
        var scopes: [BraceScope] = []
        var headerBuffer = ""
        var headerStartLine = 0
        var headerStartColumn = 1

        for (index, line) in lines.enumerated() {
            let lineNumber = index + 1
            let trimmed = trimWhitespace(line)

            if trimmed.isEmpty {
                continue
            }

            if !builder.isExhausted,
               scopes.last?.allowsNestedDeclarations ?? true,
               let varMatch = regexMatch(cssVariableRegex, in: line),
               let varCap = captureGroup(varMatch, index: 1, in: line)
            {
                builder.emit(
                    name: varCap.text,
                    kind: .variable,
                    keywordLabel: "--",
                    line: lineNumber,
                    column: varCap.column,
                    endLine: lineNumber,
                    parent: scopes.last?.node
                )
            }

            // Scan character-by-character for `{`, `}`, `;` to cleanly handle single-line & multi-line selectors
            let units = Array(line.utf16)
            var segStart = 0
            for i in 0..<units.count {
                let u = units[i]
                if u == 59 /* ; */ {
                    headerBuffer = ""
                    headerStartLine = 0
                    segStart = i + 1
                } else if u == 123 /* { */ {
                    let seg = trimWhitespace(String(utf16CodeUnits: Array(units[segStart..<i]), count: i - segStart))
                    if !seg.isEmpty && headerBuffer.isEmpty {
                        headerStartLine = lineNumber
                        headerStartColumn = firstNonWhitespaceColumnInSlice(units: units, start: segStart, end: i)
                    }
                    let combined = trimWhitespace(headerBuffer.isEmpty ? seg : "\(headerBuffer) \(seg)")
                    headerBuffer = ""

                    braceDepth += 1
                    if !builder.isExhausted,
                       scopes.last?.allowsNestedDeclarations ?? true,
                       !combined.isEmpty,
                       !combined.hasPrefix("--")
                    {
                        let parentNode = scopes.last?.node
                        if let mediaMatch = regexMatch(cssMediaRegex, in: combined) {
                            let cond = captureGroup(mediaMatch, index: 1, in: combined)?.text.trimmingCharacters(in: .whitespaces) ?? ""
                            let name = cond.isEmpty ? "@media" : cond
                            if let node = builder.emit(
                                name: name,
                                kind: .module,
                                keywordLabel: "@media",
                                line: headerStartLine,
                                column: headerStartColumn,
                                parent: parentNode
                            ) {
                                scopes.append(BraceScope(node: node, bodyBraceDepth: braceDepth, allowsNestedDeclarations: true, kind: .module))
                            }
                        } else if let kfMatch = regexMatch(cssKeyframesRegex, in: combined),
                                  let kfName = captureGroup(kfMatch, index: 1, in: combined)
                        {
                            if let node = builder.emit(
                                name: kfName.text,
                                kind: .module,
                                keywordLabel: "@keyframes",
                                line: headerStartLine,
                                column: headerStartColumn,
                                parent: parentNode
                            ) {
                                scopes.append(BraceScope(node: node, bodyBraceDepth: braceDepth, allowsNestedDeclarations: false, kind: .module))
                            }
                        } else if !combined.hasPrefix("@") {
                            let normalizedSelector = combined.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                            if let node = builder.emit(
                                name: normalizedSelector,
                                kind: .selector,
                                keywordLabel: "selector",
                                line: headerStartLine,
                                column: headerStartColumn,
                                parent: parentNode
                            ) {
                                scopes.append(BraceScope(node: node, bodyBraceDepth: braceDepth, allowsNestedDeclarations: true, kind: .selector))
                            }
                        }
                    }
                    headerStartLine = 0
                    segStart = i + 1
                } else if u == 125 /* } */ {
                    headerBuffer = ""
                    headerStartLine = 0
                    while let top = scopes.last, braceDepth <= top.bodyBraceDepth {
                        top.node.endLine = lineNumber
                        scopes.removeLast()
                    }
                    braceDepth = max(0, braceDepth - 1)
                    segStart = i + 1
                }
            }

            if segStart < units.count {
                let tail = trimWhitespace(String(utf16CodeUnits: Array(units[segStart..<units.count]), count: units.count - segStart))
                if !tail.isEmpty && !tail.hasSuffix(";") {
                    if headerBuffer.isEmpty {
                        headerStartLine = lineNumber
                        headerStartColumn = firstNonWhitespaceColumnInSlice(units: units, start: segStart, end: units.count)
                        headerBuffer = tail
                    } else {
                        headerBuffer += " " + tail
                    }
                }
            }
        }

        while let top = scopes.popLast() {
            top.node.endLine = max(top.node.line, lines.count)
        }
    }

    private static func firstNonWhitespaceColumnInSlice(units: [UInt16], start: Int, end: Int) -> Int {
        var idx = start
        while idx < end && (units[idx] == 32 || units[idx] == 9) {
            idx += 1
        }
        return oneIndexedColumn(ofUTF16Offset: idx)
    }

    // MARK: - HTML

    private static let htmlSemanticTags: Set<String> = [
        "header", "nav", "main", "section", "article", "aside", "footer",
    ]
    private static let htmlVoidTags: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr",
    ]
    private static let htmlIdAttrRegex = compileRegex(#"\bid\s*=\s*(?:"([^"]+)"|'([^']+)')(?:\s|/|>|$)"#, options: [.caseInsensitive])

    private struct HTMLTagFrame {
        let tagName: String
        let emittedNode: SymbolNode?
    }

    private static func extractHTML(original: String, builder: OutlineBuilder) {
        let nsOriginal = original as NSString
        let totalLength = nsOriginal.length
        guard totalLength > 0 else { return }

        let tokens = SyntaxLexicalScanner.scan(original, mode: .html)
        var units = [UInt16](repeating: 0, count: totalLength)
        nsOriginal.getCharacters(&units, range: NSRange(location: 0, length: totalLength))

        // Mask comments (`<!-- ... -->`) in place so commented tags are completely ignored while
        // preserving exact line numbers and original attribute `id="..."` values.
        for token in tokens where token.kind == .comment {
            let s = max(0, token.range.location)
            let e = min(totalLength, token.range.upperBound)
            if s < e {
                for idx in s..<e where units[idx] != 10 {
                    units[idx] = 32
                }
            }
        }

        // Track string token ranges to skip `>` inside quoted attributes cleanly.
        var stringEndByStart: [Int: Int] = [:]
        for token in tokens where token.kind == .string {
            stringEndByStart[token.range.location] = token.range.upperBound
        }

        var tagStack: [HTMLTagFrame] = []
        var lineNumber = 1
        var lineStartOffset = 0
        var rawTextEndTag: String?

        var i = 0
        while i < totalLength {
            let u = units[i]
            if u == 10 {
                lineNumber += 1
                lineStartOffset = i + 1
                i += 1
                continue
            }

            if let rawEnd = rawTextEndTag {
                if u == 60 /* < */,
                   i + 1 < totalLength,
                   units[i + 1] == 47 /* / */,
                   let closeGT = matchHTMLClosingRawTagEnd(
                       in: units,
                       nameStart: i + 2,
                       tagLower: rawEnd,
                       lineNumber: &lineNumber,
                       lineStartOffset: &lineStartOffset
                   )
                {
                    rawTextEndTag = nil
                    i = closeGT + 1
                    continue
                }
                i += 1
                continue
            }

            guard u == 60 /* < */, i + 1 < totalLength else {
                i += 1
                continue
            }

            let next = units[i + 1]
            // Skip declarations like `<!DOCTYPE ...>` or processing instructions `<?xml ...?>`
            if next == 33 || next == 63 {
                i += 1
                continue
            }

            let tagOpenLine = lineNumber
            let tagColumn = oneIndexedColumn(ofUTF16Offset: i - lineStartOffset)

            // Scan until closing `>` while respecting attribute strings and tracking `\n`
            var j = i + 1
            while j < totalLength {
                if units[j] == 10 {
                    lineNumber += 1
                    lineStartOffset = j + 1
                    j += 1
                    continue
                }
                if let strEnd = stringEndByStart[j] {
                    // Advance line counter across multiline attribute strings
                    var k = j
                    let clampedEnd = min(totalLength, strEnd)
                    while k < clampedEnd {
                        if units[k] == 10 {
                            lineNumber += 1
                            lineStartOffset = k + 1
                        }
                        k += 1
                    }
                    j = clampedEnd
                    continue
                }
                if units[j] == 62 /* > */ {
                    break
                }
                j += 1
            }

            guard j < totalLength && units[j] == 62 else { break }
            let tagEndLine = lineNumber
            let tagContent = String(utf16CodeUnits: Array(units[(i + 1)..<j]), count: j - (i + 1))
            let trimmedTag = trimWhitespace(tagContent)

            if trimmedTag.hasPrefix("/") {
                let closeName = trimmedTag.dropFirst()
                    .split(whereSeparator: { $0.isWhitespace })
                    .first?
                    .lowercased() ?? ""
                if let matchIdx = tagStack.lastIndex(where: { $0.tagName == closeName }) {
                    while tagStack.count > matchIdx {
                        let frame = tagStack.removeLast()
                        if let node = frame.emittedNode {
                            node.endLine = max(node.line, tagEndLine)
                        }
                    }
                }
            } else if let tagName = parseHTMLTagName(from: trimmedTag) {
                let lowerTag = tagName.lowercased()
                let isSelfClosing = trimmedTag.hasSuffix("/") || htmlVoidTags.contains(lowerTag)

                if !isSelfClosing && (lowerTag == "script" || lowerTag == "style") {
                    rawTextEndTag = lowerTag
                    i = j + 1
                    continue
                }

                let idValue = parseHTMLIdAttribute(from: trimmedTag)
                let shouldEmit = htmlSemanticTags.contains(lowerTag) || idValue != nil
                var emittedNode: SymbolNode?

                if shouldEmit && !builder.isExhausted {
                    let parentNode = tagStack.last(where: { $0.emittedNode != nil })?.emittedNode
                    let displayName = if let idValue {
                        "\(lowerTag)#\(idValue)"
                    } else {
                        lowerTag
                    }
                    emittedNode = builder.emit(
                        name: displayName,
                        kind: .selector,
                        keywordLabel: lowerTag,
                        line: tagOpenLine,
                        column: tagColumn,
                        endLine: isSelfClosing ? tagEndLine : nil,
                        parent: parentNode
                    )
                }

                if !isSelfClosing {
                    tagStack.append(HTMLTagFrame(tagName: lowerTag, emittedNode: emittedNode))
                }
            }

            i = j + 1
        }

        let totalLines = lineNumber
        while let frame = tagStack.popLast() {
            if let node = frame.emittedNode {
                node.endLine = max(node.line, totalLines)
            }
        }
    }

    private static func matchHTMLClosingRawTagEnd(
        in units: [UInt16],
        nameStart: Int,
        tagLower: String,
        lineNumber: inout Int,
        lineStartOffset: inout Int
    ) -> Int? {
        let count = units.count
        let targetUnits = Array(tagLower.utf16)
        let len = targetUnits.count
        guard nameStart + len < count else { return nil }
        for offset in 0..<len where (units[nameStart + offset] | 32) != targetUnits[offset] {
            return nil
        }
        var j = nameStart + len
        let boundary = units[j]
        guard boundary == 32 || boundary == 9 || boundary == 10 || boundary == 13 || boundary == 62 || boundary == 47 else {
            return nil
        }
        while j < count {
            if units[j] == 10 {
                lineNumber += 1
                lineStartOffset = j + 1
            } else if units[j] == 62 /* > */ {
                return j
            }
            j += 1
        }
        return nil
    }

    private static func parseHTMLTagName(from trimmedTag: String) -> String? {
        var name = ""
        for ch in trimmedTag {
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == ":") {
                name.append(ch)
            } else {
                break
            }
        }
        return name.isEmpty ? nil : name
    }

    private static func parseHTMLIdAttribute(from trimmedTag: String) -> String? {
        guard let match = regexMatch(htmlIdAttrRegex, in: trimmedTag) else { return nil }
        if let doubleQuoted = captureGroup(match, index: 1, in: trimmedTag) {
            return doubleQuoted.text
        }
        if let singleQuoted = captureGroup(match, index: 2, in: trimmedTag) {
            return singleQuoted.text
        }
        return nil
    }

    // MARK: - Shell

    private static let shellKeywordFuncRegex = compileRegex(
        #"^\s*function\s+([A-Za-z_][A-Za-z0-9_-]*)\b"#
    )
    private static let shellParenFuncRegex = compileRegex(
        #"^\s*([A-Za-z_][A-Za-z0-9_-]*)\s*\(\s*\)\s*(?:\{|$)"#
    )
    private static let shellExportRegex = compileRegex(
        #"^\s*export\s+([A-Za-z_][A-Za-z0-9_]*)\s*="#
    )

    private static func extractShell(masked: String, builder: OutlineBuilder) {
        let lines = splitLines(masked)
        var braceDepth = 0
        var scopes: [BraceScope] = []
        var pending: PendingBraceHeader?

        for (index, line) in lines.enumerated() {
            let lineNumber = index + 1
            let topScope = scopes.last

            if !builder.isExhausted && braceDepth == 0 && topScope == nil {
                if let match = regexMatch(shellKeywordFuncRegex, in: line),
                   let cap = captureGroup(match, index: 1, in: line)
                {
                    finalizePending(&pending)
                    if let node = builder.emit(
                        name: cap.text,
                        kind: .function,
                        keywordLabel: "function",
                        line: lineNumber,
                        column: cap.column
                    ) {
                        pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: false, kind: .function)
                    }
                } else if let match = regexMatch(shellParenFuncRegex, in: line),
                          let cap = captureGroup(match, index: 1, in: line)
                {
                    finalizePending(&pending)
                    if let node = builder.emit(
                        name: cap.text,
                        kind: .function,
                        keywordLabel: "function",
                        line: lineNumber,
                        column: cap.column
                    ) {
                        pending = PendingBraceHeader(node: node, expectedDepth: braceDepth, allowsNestedDeclarations: false, kind: .function)
                    }
                } else if let match = regexMatch(shellExportRegex, in: line),
                          let cap = captureGroup(match, index: 1, in: line)
                {
                    finalizePending(&pending)
                    builder.emit(
                        name: cap.text,
                        kind: .variable,
                        keywordLabel: "export",
                        line: lineNumber,
                        column: cap.column,
                        endLine: lineNumber
                    )
                }
            }

            applyBraceTransitions(in: line, lineNumber: lineNumber, braceDepth: &braceDepth, scopes: &scopes, pending: &pending)
        }

        flushAllScopes(&scopes, pending: &pending, eofLine: lines.count)
    }

    // MARK: - SQL

    private static let sqlCreateRegex = compileRegex(
        #"^\s*CREATE\s+(?:OR\s+REPLACE\s+)?(?:(?:TEMP|TEMPORARY|MATERIALIZED|UNIQUE)\s+)*(TABLE|VIEW|FUNCTION|INDEX)\s+(?:IF\s+NOT\s+EXISTS\s+)?("?[A-Za-z_][A-Za-z0-9_$.]*"?)"#,
        options: [.caseInsensitive]
    )
    private static let sqlCreateKeywordStartRegex = compileRegex(
        #"^\s*CREATE\b"#,
        options: [.caseInsensitive]
    )

    private static func extractSQL(masked: String, builder: OutlineBuilder) {
        let lines = splitLines(masked)
        var activeNode: SymbolNode?
        var statementPrefix = ""
        var statementStartLine = 0
        var inDollarQuote = false

        for (index, line) in lines.enumerated() {
            let lineNumber = index + 1
            let trimmed = trimWhitespace(line)
            if trimmed.isEmpty { continue }

            // Toggle `$$` dollar-quoted blocks (e.g. PL/pgSQL function bodies) so internal `;` don't close early.
            let dollarCount = countOccurrences(of: "$$", in: line)
            let endsWithStatementSemicolon: Bool
            if dollarCount > 0 {
                let startsOpen = inDollarQuote
                if dollarCount % 2 == 1 {
                    inDollarQuote.toggle()
                }
                endsWithStatementSemicolon = !inDollarQuote && (startsOpen ? lineHasSemicolonAfterLastDollar(line) : line.contains(";"))
            } else {
                endsWithStatementSemicolon = !inDollarQuote && line.contains(";")
            }

            if activeNode != nil && !inDollarQuote, regexMatch(sqlCreateRegex, in: line) != nil {
                activeNode?.endLine = max(activeNode?.line ?? lineNumber, lineNumber - 1)
                activeNode = nil
                statementPrefix = ""
            }

            if activeNode == nil {
                if statementPrefix.isEmpty || regexMatch(sqlCreateRegex, in: line) != nil || regexMatch(sqlCreateKeywordStartRegex, in: line) != nil {
                    statementStartLine = lineNumber
                    statementPrefix = line
                } else {
                    statementPrefix += " " + trimmed
                }

                if !builder.isExhausted,
                   let match = regexMatch(sqlCreateRegex, in: statementPrefix),
                   let objKindCap = captureGroup(match, index: 1, in: statementPrefix),
                   let nameCap = captureGroup(match, index: 2, in: statementPrefix)
                {
                    let upperKind = objKindCap.text.uppercased()
                    let kind: DocumentSymbolKind
                    switch upperKind {
                    case "TABLE": kind = .struct
                    case "VIEW": kind = .interface
                    case "FUNCTION": kind = .function
                    case "INDEX": kind = .property
                    default: kind = .struct
                    }
                    let cleanName = nameCap.text.replacingOccurrences(of: "\"", with: "")
                    let column = findSQLNameColumn(name: cleanName, rawMatchName: nameCap.text, in: line) ?? firstNonWhitespaceColumn(in: line)
                    let node = builder.emit(
                        name: cleanName,
                        kind: kind,
                        keywordLabel: upperKind,
                        line: statementStartLine,
                        column: column
                    )
                    if endsWithStatementSemicolon {
                        node?.endLine = lineNumber
                        statementPrefix = ""
                    } else {
                        activeNode = node
                        statementPrefix = ""
                    }
                    continue
                }
            }

            if endsWithStatementSemicolon {
                if let node = activeNode {
                    node.endLine = lineNumber
                    activeNode = nil
                }
                statementPrefix = ""
            }
        }
    }

    private static func countOccurrences(of needle: String, in haystack: String) -> Int {
        var count = 0
        var searchStart = haystack.startIndex
        while let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            count += 1
            searchStart = range.upperBound
        }
        return count
    }

    private static func lineHasSemicolonAfterLastDollar(_ line: String) -> Bool {
        guard let lastDollar = line.range(of: "$$", options: .backwards) else {
            return line.contains(";")
        }
        return line[lastDollar.upperBound...].contains(";")
    }

    private static func findSQLNameColumn(name: String, rawMatchName: String, in line: String) -> Int? {
        if let range = line.range(of: rawMatchName) {
            return oneIndexedColumn(ofUTF16Offset: line.utf16.distance(from: line.startIndex, to: range.lowerBound))
        }
        if let range = line.range(of: name) {
            return oneIndexedColumn(ofUTF16Offset: line.utf16.distance(from: line.startIndex, to: range.lowerBound))
        }
        return nil
    }

    // MARK: - Shared Token & Identifier Readers

    private static func finalizePending(_ pending: inout PendingBraceHeader?) {
        if let p = pending {
            p.node.endLine = p.node.line
            pending = nil
        }
    }

    private static func firstNonWhitespaceColumn(in line: String) -> Int {
        var idx = 0
        for u in line.utf16 {
            if u == 32 || u == 9 {
                idx += 1
            } else {
                break
            }
        }
        return oneIndexedColumn(ofUTF16Offset: idx)
    }

    private static func isASCIIIdentifierUTF16(_ u: UInt16) -> Bool {
        (48...57).contains(u)
            || (65...90).contains(u)
            || (97...122).contains(u)
            || u == 95
    }

    private static func isIdentifierStart(_ s: UnicodeScalar) -> Bool {
        (s.value >= 65 && s.value <= 90)
            || (s.value >= 97 && s.value <= 122)
            || s.value == 95
            || s.value == 36
    }

    private static func isIdentifierContinue(_ s: UnicodeScalar) -> Bool {
        isIdentifierStart(s) || (s.value >= 48 && s.value <= 57)
    }

    private static func readWord(_ units: [UInt16], from index: Int) -> (String, Int)? {
        let count = units.count
        guard index < count else { return nil }
        let first = units[index]
        guard (65...90).contains(first) || (97...122).contains(first) || first == 95 else {
            return nil
        }
        var end = index + 1
        while end < count && isASCIIIdentifierUTF16(units[end]) {
            end += 1
        }
        let word = String(utf16CodeUnits: Array(units[index..<end]), count: end - index)
        return (word, index)
    }

    private static func readSwiftIdentifier(_ units: [UInt16], from index: Int) -> (String, Int)? {
        let count = units.count
        guard index < count else { return nil }
        if units[index] == 96 /* backtick */ {
            var end = index + 1
            while end < count && units[end] != 96 {
                end += 1
            }
            guard end < count, end > index + 1 else { return nil }
            let ident = String(utf16CodeUnits: Array(units[(index + 1)..<end]), count: end - (index + 1))
            return (ident, index)
        }
        return readWord(units, from: index)
    }

    private static func readDottedIdentifier(_ units: [UInt16], from index: Int) -> (String, Int)? {
        guard let (firstWord, start) = readSwiftIdentifier(units, from: index) else { return nil }
        var end = start + (units[start] == 96 ? firstWord.utf16.count + 2 : firstWord.utf16.count)
        let count = units.count
        var result = firstWord
        while end < count && units[end] == 46 /* . */ {
            let afterDot = end + 1
            guard let (nextWord, nextStart) = readSwiftIdentifier(units, from: afterDot) else { break }
            result += "." + nextWord
            end = nextStart + (units[nextStart] == 96 ? nextWord.utf16.count + 2 : nextWord.utf16.count)
        }
        return (result, start)
    }

    private static func readSwiftOperator(_ units: [UInt16], from index: Int) -> (String, Int)? {
        let operatorChars: Set<UInt16> = [43, 45, 42, 47, 37, 61, 33, 60, 62, 38, 124, 94, 126]
        var end = index
        while end < units.count && operatorChars.contains(units[end]) {
            end += 1
        }
        guard end > index else { return nil }
        return (String(utf16CodeUnits: Array(units[index..<end]), count: end - index), index)
    }
}
