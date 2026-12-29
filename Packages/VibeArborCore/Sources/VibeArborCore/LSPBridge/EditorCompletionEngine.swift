import Darwin
import Foundation
import VibeArborContracts

/// Result of a context-aware editor completion query, including the UTF-16 length before the caret to replace.
public struct EditorCompletionResult: Sendable, Equatable {
    public let replaceLengthUTF16: Int
    public let items: [EditorCompletionItem]

    public init(replaceLengthUTF16: Int, items: [EditorCompletionItem]) {
        self.replaceLengthUTF16 = replaceLengthUTF16
        self.items = items
    }
}

/// Multi-language, context-aware offline completion engine for the VibeArbor code editor.
public enum EditorCompletionEngine {
    private static let maxItems = 32
    private static let maxSiblingImportFiles = 12
    private static let maxSiblingImportBytes = 64 * 1024
    private static let maxTagContextWindowUTF16 = 8_192
    private static let maxLineContextWindowUTF16 = 512

    private static let memberAccessRegex = try! NSRegularExpression(
        pattern: #"([A-Za-z_$][A-Za-z0-9_$]*(?:\.[A-Za-z_$][A-Za-z0-9_$]*)*)\.([A-Za-z_$][A-Za-z0-9_$]*)?$"#
    )
    private static let jsxTagPrefixRegex = try! NSRegularExpression(
        pattern: #"<([A-Za-z_][A-Za-z0-9_.]*)?$"#
    )
    private static let htmlTagPrefixRegex = try! NSRegularExpression(
        pattern: #"<([A-Za-z_][A-Za-z0-9_:-]*)?$"#
    )
    private static let classAttributeRegex = try! NSRegularExpression(
        pattern: #"(?:className|class)\s*=\s*(["'])([^"']*)$"#
    )
    private static let cssVarArgumentRegex = try! NSRegularExpression(
        pattern: #"var\(\s*(--[A-Za-z0-9_-]*)?$"#
    )
    private static let cssPropertyValueRegex = try! NSRegularExpression(
        pattern: #"(?:^|[;{])\s*([a-z-]+)\s*:\s*([^;{}]*)$"#
    )
    private static let identifiersRegex = try! NSRegularExpression(
        pattern: #"\b[A-Za-z_$][A-Za-z0-9_$]{1,}\b"#
    )
    private static let documentClassNamesRegex = try! NSRegularExpression(
        pattern: #"(?:className|class)\s*=\s*["']([^"']+)["']"#
    )
    private static let cssCustomPropertiesRegex = try! NSRegularExpression(
        pattern: #"--[A-Za-z0-9_-]+"#
    )
    private static let jsonKeysRegex = try! NSRegularExpression(
        pattern: #""([A-Za-z0-9_@./-]+)"\s*:"#
    )
    private static let yamlKeysRegex = try! NSRegularExpression(
        pattern: #"(?m)^[ \t]*(?:-\s+)?([A-Za-z0-9_.-]+)\s*:"#
    )
    private static let relativeImportRegex = try! NSRegularExpression(
        pattern: #"(?:from|import)\s*\(?\s*['"](\.[^'"]+)['"]"#
    )
    private static let exportDeclRegex = try! NSRegularExpression(
        pattern: #"export\s+(?:default\s+)?(?:declare\s+)?(?:async\s+)?(?:function\*?|const|let|var|class|interface|type|enum)\s+([A-Za-z_$][A-Za-z0-9_$]*)"#
    )
    private static let exportBraceRegex = try! NSRegularExpression(
        pattern: #"export\s+(?:type\s+)?\{([^}]+)\}"#
    )

    private enum Language {
        case tsjs(isJSX: Bool)
        case html(isSVG: Bool)
        case css
        case markdown
        case json(fileName: String)
        case yaml(filePath: String)
        case toml
        case shell
        case swift
        case rust
        case plainText
    }

    private struct Candidate {
        let item: EditorCompletionItem
        let priority: Int
    }

    // MARK: - Public Entry Points

    /// Backward-compatible prefix-only completion lookup.
    public static func completions(
        for prefix: String,
        in content: String,
        filePath: String
    ) -> [EditorCompletionItem] {
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let language = detectLanguage(filePath: filePath)
        let candidates = fallbackCandidates(for: language, content: content, filePath: filePath)
        return rankAndFilter(
            candidates: candidates,
            prefix: trimmed,
            explicitTrigger: trimmed.isEmpty
        )
    }

    /// Computes context-aware completions at `cursorUTF16Offset` inside `content`.
    public static func completionResult(
        in content: String,
        cursorUTF16Offset: Int,
        filePath: String,
        workspaceRoot: String? = nil,
        explicitTrigger: Bool = false
    ) -> EditorCompletionResult {
        let nsContent = content as NSString
        let clampedOffset = max(0, min(cursorUTF16Offset, nsContent.length))
        let beforeCursor = nsContent.substring(to: clampedOffset)
        let linePrefix = currentLine(in: beforeCursor)
        let language = detectLanguage(filePath: filePath)

        switch language {
        case let .tsjs(isJSX):
            return completeTSJS(
                beforeCursor: beforeCursor,
                linePrefix: linePrefix,
                fullContent: content,
                filePath: filePath,
                workspaceRoot: workspaceRoot,
                isJSX: isJSX,
                explicitTrigger: explicitTrigger
            )
        case let .html(isSVG):
            return completeHTML(
                beforeCursor: beforeCursor,
                linePrefix: linePrefix,
                fullContent: content,
                isSVG: isSVG,
                explicitTrigger: explicitTrigger
            )
        case .css:
            return completeCSS(
                beforeCursor: beforeCursor,
                linePrefix: linePrefix,
                fullContent: content,
                explicitTrigger: explicitTrigger
            )
        case .markdown:
            return completeMarkdown(
                beforeCursor: beforeCursor,
                linePrefix: linePrefix,
                fullContent: content,
                explicitTrigger: explicitTrigger
            )
        case let .json(fileName):
            return completeJSON(
                beforeCursor: beforeCursor,
                linePrefix: linePrefix,
                fullContent: content,
                fileName: fileName,
                explicitTrigger: explicitTrigger
            )
        case let .yaml(path):
            return completeYAML(
                beforeCursor: beforeCursor,
                linePrefix: linePrefix,
                fullContent: content,
                filePath: path,
                explicitTrigger: explicitTrigger
            )
        case .toml:
            return completeGeneric(
                beforeCursor: beforeCursor,
                fullContent: content,
                keywords: tomlKeywords,
                snippets: tomlSnippets,
                allowHyphenInPrefix: true,
                explicitTrigger: explicitTrigger
            )
        case .shell:
            return completeGeneric(
                beforeCursor: beforeCursor,
                fullContent: content,
                keywords: shellKeywords,
                snippets: shellSnippets,
                allowHyphenInPrefix: true,
                explicitTrigger: explicitTrigger
            )
        case .swift:
            return completeGeneric(
                beforeCursor: beforeCursor,
                fullContent: content,
                keywords: swiftKeywords,
                snippets: swiftSnippets,
                allowHyphenInPrefix: false,
                explicitTrigger: explicitTrigger
            )
        case .rust:
            return completeGeneric(
                beforeCursor: beforeCursor,
                fullContent: content,
                keywords: rustKeywords,
                snippets: rustSnippets,
                allowHyphenInPrefix: false,
                explicitTrigger: explicitTrigger
            )
        case .plainText:
            return completeGeneric(
                beforeCursor: beforeCursor,
                fullContent: content,
                keywords: [],
                snippets: [],
                allowHyphenInPrefix: false,
                explicitTrigger: explicitTrigger
            )
        }
    }

    // MARK: - Language Detection

    private static func detectLanguage(filePath: String) -> Language {
        let url = URL(fileURLWithPath: filePath)
        let ext = url.pathExtension.lowercased()
        let fileName = url.lastPathComponent.lowercased()

        switch ext {
        case "tsx", "jsx":
            return .tsjs(isJSX: true)
        case "ts", "mts", "cts", "js", "mjs", "cjs":
            return .tsjs(isJSX: ext == "js")
        case "html", "htm":
            return .html(isSVG: false)
        case "svg":
            return .html(isSVG: true)
        case "css", "scss":
            return .css
        case "md", "mdx", "markdown":
            return .markdown
        case "json", "jsonc", "webmanifest":
            return .json(fileName: fileName)
        case "yml", "yaml":
            return .yaml(filePath: filePath)
        case "toml":
            return .toml
        case "sh", "zsh", "bash":
            return .shell
        case "swift":
            return .swift
        case "rs":
            return .rust
        default:
            return .plainText
        }
    }

    // MARK: - TypeScript / JavaScript / TSX / JSX

    private static func completeTSJS(
        beforeCursor: String,
        linePrefix: String,
        fullContent: String,
        filePath: String,
        workspaceRoot: String?,
        isJSX: Bool,
        explicitTrigger: Bool
    ) -> EditorCompletionResult {
        // 1. Inside className="..." or class="..."
        if let classPrefix = extractClassAttributeToken(in: linePrefix) {
            if classPrefix.isEmpty && !explicitTrigger {
                return EditorCompletionResult(replaceLengthUTF16: 0, items: [])
            }
            var candidates: [Candidate] = tailwindUtilities.map { util in
                Candidate(
                    item: EditorCompletionItem(
                        id: "tw:\(util)",
                        label: util,
                        insertText: util,
                        detail: "Tailwind utility",
                        kind: "property"
                    ),
                    priority: 90
                )
            }
            for cls in extractDocumentClassNames(from: fullContent) {
                candidates.append(
                    Candidate(
                        item: EditorCompletionItem(
                            id: "doc-class:\(cls)",
                            label: cls,
                            insertText: cls,
                            detail: "Document class",
                            kind: "value"
                        ),
                        priority: 80
                    )
                )
            }
            return EditorCompletionResult(
                replaceLengthUTF16: classPrefix.utf16.count,
                items: rankAndFilter(candidates: candidates, prefix: classPrefix, explicitTrigger: explicitTrigger)
            )
        }

        // 2. Member access after `.` (triggers even when member prefix is empty!)
        if let (receiver, memberPrefix) = extractMemberAccess(in: linePrefix) {
            var candidates: [Candidate] = []
            if let builtinMembers = builtInReceiverMembers[receiver] {
                for member in builtinMembers {
                    candidates.append(
                        Candidate(
                            item: EditorCompletionItem(
                                id: "member:\(receiver).\(member.name)",
                                label: member.name,
                                insertText: member.name,
                                detail: "\(receiver).\(member.name)",
                                kind: member.kind
                            ),
                            priority: 120
                        )
                    )
                }
            }

            let docMembers = extractDocumentMembers(forReceiver: receiver, in: fullContent)
            for member in docMembers {
                candidates.append(
                    Candidate(
                        item: EditorCompletionItem(
                            id: "doc-member:\(receiver).\(member)",
                            label: member,
                            insertText: member,
                            detail: "Member of \(receiver)",
                            kind: "property"
                        ),
                        priority: 115
                    )
                )
            }

            for proto in commonPrototypeMembers {
                candidates.append(
                    Candidate(
                        item: EditorCompletionItem(
                            id: "proto:\(proto.name)",
                            label: proto.name,
                            insertText: proto.name,
                            detail: proto.detail,
                            kind: proto.kind
                        ),
                        priority: 60
                    )
                )
            }

            return EditorCompletionResult(
                replaceLengthUTF16: memberPrefix.utf16.count,
                items: rankAndFilter(candidates: candidates, prefix: memberPrefix, explicitTrigger: true)
            )
        }

        // 3. JSX tag opening `<Tag`
        if isJSX, let tagMatch = extractJSXTagPrefix(in: beforeCursor) {
            if !tagMatch.prefix.isEmpty || tagMatch.isJSXOpenPosition || explicitTrigger {
                var candidates: [Candidate] = []
                for ident in extractCapitalizedIdentifiers(from: fullContent) {
                    candidates.append(
                        Candidate(
                            item: EditorCompletionItem(
                                id: "jsx-comp:\(ident)",
                                label: ident,
                                insertText: ident,
                                detail: "Component",
                                kind: "type"
                            ),
                            priority: 110
                        )
                    )
                }
                for tag in htmlAndJSXTags {
                    candidates.append(
                        Candidate(
                            item: EditorCompletionItem(
                                id: "jsx-tag:\(tag)",
                                label: tag,
                                insertText: tag,
                                detail: "JSX tag",
                                kind: "type"
                            ),
                            priority: 95
                        )
                    )
                }
                return EditorCompletionResult(
                    replaceLengthUTF16: tagMatch.prefix.utf16.count,
                    items: rankAndFilter(candidates: candidates, prefix: tagMatch.prefix, explicitTrigger: true)
                )
            }
        }

        // 4. Inside open JSX `<Tag ...>` attributes
        if isJSX, isInsideOpenHTMLOrJSXTag(beforeCursor) {
            let attrPrefix = trailingToken(in: beforeCursor, allowHyphen: true)
            if !attrPrefix.isEmpty || explicitTrigger {
                let candidates = reactHTMLAttributes.map { attr in
                    Candidate(
                        item: EditorCompletionItem(
                            id: "jsx-attr:\(attr)",
                            label: attr,
                            insertText: attr,
                            detail: "JSX attribute",
                            kind: "property"
                        ),
                        priority: 100
                    )
                }
                return EditorCompletionResult(
                    replaceLengthUTF16: attrPrefix.utf16.count,
                    items: rankAndFilter(candidates: candidates, prefix: attrPrefix, explicitTrigger: explicitTrigger)
                )
            }
        }

        // 5. General TS/JS keywords, utility types, React hooks, snippets, document symbols, workspace sibling exports
        let prefix = trailingIdentifier(in: beforeCursor)
        if prefix.isEmpty && !explicitTrigger {
            return EditorCompletionResult(replaceLengthUTF16: 0, items: [])
        }

        var candidates = tsjsGeneralCandidates(fullContent: fullContent, isJSX: isJSX)
        if let workspaceRoot, !workspaceRoot.isEmpty {
            let exports = resolveRelativeImportExports(
                in: fullContent,
                filePath: filePath,
                workspaceRoot: workspaceRoot
            )
            for exp in exports {
                candidates.append(
                    Candidate(
                        item: EditorCompletionItem(
                            id: "import:\(exp.name):\(exp.specifier)",
                            label: exp.name,
                            insertText: exp.name,
                            detail: "Export from \(exp.specifier)",
                            kind: "import"
                        ),
                        priority: 105
                    )
                )
            }
        }

        return EditorCompletionResult(
            replaceLengthUTF16: prefix.utf16.count,
            items: rankAndFilter(candidates: candidates, prefix: prefix, explicitTrigger: explicitTrigger)
        )
    }

    private static func tsjsGeneralCandidates(fullContent: String, isJSX: Bool) -> [Candidate] {
        var candidates: [Candidate] = []
        for kw in tsjsKeywords {
            candidates.append(
                Candidate(
                    item: EditorCompletionItem(
                        id: "keyword:\(kw)",
                        label: kw,
                        insertText: kw,
                        detail: "Keyword",
                        kind: "keyword"
                    ),
                    priority: 90
                )
            )
        }
        for typeName in tsUtilityTypes {
            candidates.append(
                Candidate(
                    item: EditorCompletionItem(
                        id: "type:\(typeName)",
                        label: typeName,
                        insertText: typeName,
                        detail: "TypeScript utility",
                        kind: "type"
                    ),
                    priority: 85
                )
            )
        }
        if isJSX {
            for hook in reactHooks {
                candidates.append(
                    Candidate(
                        item: EditorCompletionItem(
                            id: "hook:\(hook)",
                            label: hook,
                            insertText: hook,
                            detail: "React Hook",
                            kind: "function"
                        ),
                        priority: 92
                    )
                )
            }
        }
        for snippet in tsjsSnippets {
            candidates.append(
                Candidate(
                    item: EditorCompletionItem(
                        id: "snippet:\(snippet.label)",
                        label: snippet.label,
                        insertText: snippet.insertText,
                        detail: snippet.detail,
                        kind: "snippet"
                    ),
                    priority: 75
                )
            )
        }
        for ident in extractIdentifiers(from: fullContent) {
            candidates.append(
                Candidate(
                    item: EditorCompletionItem(
                        id: "identifier:\(ident)",
                        label: ident,
                        insertText: ident,
                        detail: "Document symbol",
                        kind: "identifier"
                    ),
                    priority: 80
                )
            )
        }
        return candidates
    }

    // MARK: - HTML & SVG

    private static func completeHTML(
        beforeCursor: String,
        linePrefix: String,
        fullContent: String,
        isSVG: Bool,
        explicitTrigger: Bool
    ) -> EditorCompletionResult {
        if let classPrefix = extractClassAttributeToken(in: linePrefix) {
            if classPrefix.isEmpty && !explicitTrigger {
                return EditorCompletionResult(replaceLengthUTF16: 0, items: [])
            }
            var candidates: [Candidate] = tailwindUtilities.map { util in
                Candidate(
                    item: EditorCompletionItem(
                        id: "tw:\(util)",
                        label: util,
                        insertText: util,
                        detail: "Tailwind utility",
                        kind: "property"
                    ),
                    priority: 95
                )
            }
            for cls in extractDocumentClassNames(from: fullContent) {
                candidates.append(
                    Candidate(
                        item: EditorCompletionItem(
                            id: "doc-class:\(cls)",
                            label: cls,
                            insertText: cls,
                            detail: "Document class",
                            kind: "value"
                        ),
                        priority: 85
                    )
                )
            }
            return EditorCompletionResult(
                replaceLengthUTF16: classPrefix.utf16.count,
                items: rankAndFilter(candidates: candidates, prefix: classPrefix, explicitTrigger: explicitTrigger)
            )
        }

        if let tagPrefix = extractHTMLTagPrefix(in: linePrefix) {
            let tags = isSVG ? (svgTags + htmlAndJSXTags) : htmlAndJSXTags
            let candidates = tags.map { tag in
                Candidate(
                    item: EditorCompletionItem(
                        id: "html-tag:\(tag)",
                        label: tag,
                        insertText: tag,
                        detail: isSVG ? "SVG/HTML tag" : "HTML tag",
                        kind: "type"
                    ),
                    priority: 100
                )
            }
            return EditorCompletionResult(
                replaceLengthUTF16: tagPrefix.utf16.count,
                items: rankAndFilter(candidates: candidates, prefix: tagPrefix, explicitTrigger: true)
            )
        }

        if isInsideOpenHTMLOrJSXTag(beforeCursor) {
            let attrPrefix = trailingToken(in: beforeCursor, allowHyphen: true)
            if attrPrefix.isEmpty && !explicitTrigger {
                return EditorCompletionResult(replaceLengthUTF16: 0, items: [])
            }
            let attrs = isSVG ? (svgAttributes + htmlAttributes) : htmlAttributes
            let candidates = attrs.map { attr in
                Candidate(
                    item: EditorCompletionItem(
                        id: "html-attr:\(attr)",
                        label: attr,
                        insertText: attr,
                        detail: isSVG ? "SVG/HTML attribute" : "HTML attribute",
                        kind: "property"
                    ),
                    priority: 100
                )
            }
            return EditorCompletionResult(
                replaceLengthUTF16: attrPrefix.utf16.count,
                items: rankAndFilter(candidates: candidates, prefix: attrPrefix, explicitTrigger: explicitTrigger)
            )
        }

        let prefix = trailingToken(in: beforeCursor, allowHyphen: true)
        if prefix.isEmpty && !explicitTrigger {
            return EditorCompletionResult(replaceLengthUTF16: 0, items: [])
        }
        var candidates = htmlSnippets.map { snippet in
            Candidate(
                item: EditorCompletionItem(
                    id: "snippet:\(snippet.label)",
                    label: snippet.label,
                    insertText: snippet.insertText,
                    detail: snippet.detail,
                    kind: "snippet"
                ),
                priority: 85
            )
        }
        for ident in extractIdentifiers(from: fullContent) {
            candidates.append(
                Candidate(
                    item: EditorCompletionItem(
                        id: "identifier:\(ident)",
                        label: ident,
                        insertText: ident,
                        detail: "Document word",
                        kind: "identifier"
                    ),
                    priority: 70
                )
            )
        }
        return EditorCompletionResult(
            replaceLengthUTF16: prefix.utf16.count,
            items: rankAndFilter(candidates: candidates, prefix: prefix, explicitTrigger: explicitTrigger)
        )
    }

    // MARK: - CSS & SCSS

    private static func completeCSS(
        beforeCursor: String,
        linePrefix: String,
        fullContent: String,
        explicitTrigger: Bool
    ) -> EditorCompletionResult {
        let customVars = extractCSSCustomProperties(from: fullContent)

        // 1. Inside `var(--...`
        if let varPrefix = extractCSSVarArgumentPrefix(in: linePrefix) {
            let candidates = customVars.map { cssVar in
                Candidate(
                    item: EditorCompletionItem(
                        id: "css-var:\(cssVar)",
                        label: cssVar,
                        insertText: cssVar,
                        detail: "CSS custom property",
                        kind: "variable"
                    ),
                    priority: 120
                )
            }
            return EditorCompletionResult(
                replaceLengthUTF16: varPrefix.utf16.count,
                items: rankAndFilter(candidates: candidates, prefix: varPrefix, explicitTrigger: true)
            )
        }

        // 2. Context-aware property value after `property: ...`
        if let (propertyName, valuePrefix) = extractCSSPropertyValueContext(in: linePrefix) {
            var candidates: [Candidate] = []
            if let propValues = cssPropertyValues[propertyName] {
                for val in propValues {
                    candidates.append(
                        Candidate(
                            item: EditorCompletionItem(
                                id: "css-val:\(propertyName):\(val)",
                                label: val,
                                insertText: val,
                                detail: "\(propertyName) value",
                                kind: "value"
                            ),
                            priority: 120
                        )
                    )
                }
            }
            for cssVar in customVars {
                let expr = "var(\(cssVar))"
                candidates.append(
                    Candidate(
                        item: EditorCompletionItem(
                            id: "css-var-fn:\(cssVar)",
                            label: expr,
                            insertText: expr,
                            detail: "CSS variable",
                            kind: "variable"
                        ),
                        priority: 95
                    )
                )
            }
            for globalVal in ["inherit", "initial", "unset", "revert"] {
                candidates.append(
                    Candidate(
                        item: EditorCompletionItem(
                            id: "css-global:\(globalVal)",
                            label: globalVal,
                            insertText: globalVal,
                            detail: "CSS keyword",
                            kind: "keyword"
                        ),
                        priority: 70
                    )
                )
            }
            return EditorCompletionResult(
                replaceLengthUTF16: valuePrefix.utf16.count,
                items: rankAndFilter(candidates: candidates, prefix: valuePrefix, explicitTrigger: true)
            )
        }

        // 3. CSS properties, at-rules (`@...`), and custom properties (`--...`)
        let prefix = extractCSSTokenPrefix(in: linePrefix)
        if prefix.isEmpty && !explicitTrigger {
            return EditorCompletionResult(replaceLengthUTF16: 0, items: [])
        }

        var candidates: [Candidate] = []
        for atRule in cssAtRules {
            candidates.append(
                Candidate(
                    item: EditorCompletionItem(
                        id: "css-at:\(atRule)",
                        label: atRule,
                        insertText: atRule,
                        detail: "CSS at-rule",
                        kind: "keyword"
                    ),
                    priority: 100
                )
            )
        }
        for prop in cssProperties {
            candidates.append(
                Candidate(
                    item: EditorCompletionItem(
                        id: "css-prop:\(prop)",
                        label: prop,
                        insertText: prop,
                        detail: "CSS property",
                        kind: "property"
                    ),
                    priority: 95
                )
            )
        }
        for cssVar in customVars {
            candidates.append(
                Candidate(
                    item: EditorCompletionItem(
                        id: "css-var:\(cssVar)",
                        label: cssVar,
                        insertText: cssVar,
                        detail: "CSS custom property",
                        kind: "variable"
                    ),
                    priority: 105
                )
            )
        }

        return EditorCompletionResult(
            replaceLengthUTF16: prefix.utf16.count,
            items: rankAndFilter(candidates: candidates, prefix: prefix, explicitTrigger: explicitTrigger)
        )
    }

    // MARK: - Markdown

    private static func completeMarkdown(
        beforeCursor: String,
        linePrefix: String,
        fullContent: String,
        explicitTrigger: Bool
    ) -> EditorCompletionResult {
        let trimmedLine = linePrefix.trimmingCharacters(in: .whitespaces)

        // Check Markdown structural triggers at the start of the line (`> [!`, ```` ``` ````, `#`, `- [`, `[`, `![`)
        if let triggerPrefix = extractMarkdownStructuralPrefix(in: linePrefix) {
            let candidates = markdownSnippets.map { snippet in
                Candidate(
                    item: EditorCompletionItem(
                        id: "md-snip:\(snippet.label)",
                        label: snippet.label,
                        insertText: snippet.insertText,
                        detail: snippet.detail,
                        kind: "snippet"
                    ),
                    priority: 110
                )
            }
            return EditorCompletionResult(
                replaceLengthUTF16: triggerPrefix.utf16.count,
                items: rankAndFilter(candidates: candidates, prefix: triggerPrefix, explicitTrigger: true)
            )
        }

        let wordPrefix = trailingIdentifier(in: beforeCursor)
        if wordPrefix.isEmpty && trimmedLine.isEmpty && !explicitTrigger {
            return EditorCompletionResult(replaceLengthUTF16: 0, items: [])
        }
        if wordPrefix.isEmpty && !explicitTrigger {
            return EditorCompletionResult(replaceLengthUTF16: 0, items: [])
        }

        var candidates: [Candidate] = markdownSnippets.map { snippet in
            Candidate(
                item: EditorCompletionItem(
                    id: "md-snip:\(snippet.label)",
                    label: snippet.label,
                    insertText: snippet.insertText,
                    detail: snippet.detail,
                    kind: "snippet"
                ),
                priority: 85
            )
        }
        for word in extractIdentifiers(from: fullContent) {
            candidates.append(
                Candidate(
                    item: EditorCompletionItem(
                        id: "md-word:\(word)",
                        label: word,
                        insertText: word,
                        detail: "Document word",
                        kind: "identifier"
                    ),
                    priority: 75
                )
            )
        }
        return EditorCompletionResult(
            replaceLengthUTF16: wordPrefix.utf16.count,
            items: rankAndFilter(candidates: candidates, prefix: wordPrefix, explicitTrigger: explicitTrigger)
        )
    }

    // MARK: - JSON & JSONC

    private static func completeJSON(
        beforeCursor: String,
        linePrefix: String,
        fullContent: String,
        fileName: String,
        explicitTrigger: Bool
    ) -> EditorCompletionResult {
        let stringContext = extractJSONStringPrefix(in: linePrefix)
        let prefix: String
        let insideQuotes: Bool
        if let stringContext {
            prefix = stringContext
            insideQuotes = true
        } else {
            prefix = trailingToken(in: beforeCursor, allowHyphen: true)
            insideQuotes = false
        }

        if prefix.isEmpty && !explicitTrigger {
            return EditorCompletionResult(replaceLengthUTF16: 0, items: [])
        }

        let schemaEntries = jsonSchemaEntries(for: fileName, beforeCursor: beforeCursor, insideQuotes: insideQuotes)
        var candidates: [Candidate] = schemaEntries.map { entry in
            let insert = insideQuotes ? entry.key : "\"\(entry.key)\""
            let label = insideQuotes ? entry.key : "\"\(entry.key)\""
            return Candidate(
                item: EditorCompletionItem(
                    id: "json-schema:\(entry.key)",
                    label: label,
                    insertText: insert,
                    detail: entry.detail,
                    kind: entry.kind
                ),
                priority: 110
            )
        }

        if !insideQuotes {
            for literal in ["true", "false", "null"] {
                candidates.append(
                    Candidate(
                        item: EditorCompletionItem(
                            id: "json-lit:\(literal)",
                            label: literal,
                            insertText: literal,
                            detail: "JSON literal",
                            kind: "keyword"
                        ),
                        priority: 90
                    )
                )
            }
        }

        for existingKey in extractJSONKeys(from: fullContent) {
            let text = insideQuotes ? existingKey : "\"\(existingKey)\""
            candidates.append(
                Candidate(
                    item: EditorCompletionItem(
                        id: "json-doc:\(existingKey)",
                        label: text,
                        insertText: text,
                        detail: "Document key",
                        kind: "property"
                    ),
                    priority: 75
                )
            )
        }

        return EditorCompletionResult(
            replaceLengthUTF16: prefix.utf16.count,
            items: rankAndFilter(candidates: candidates, prefix: prefix, explicitTrigger: explicitTrigger)
        )
    }

    // MARK: - YAML

    private static func completeYAML(
        beforeCursor: String,
        linePrefix: String,
        fullContent: String,
        filePath: String,
        explicitTrigger: Bool
    ) -> EditorCompletionResult {
        let prefix = trailingToken(in: beforeCursor, allowHyphen: true)
        if prefix.isEmpty && !explicitTrigger {
            return EditorCompletionResult(replaceLengthUTF16: 0, items: [])
        }

        var candidates: [Candidate] = []
        let normalizedPath = filePath.lowercased()
        let fileName = URL(fileURLWithPath: filePath).lastPathComponent.lowercased()

        if normalizedPath.contains(".github/workflows/") {
            for key in githubWorkflowKeys {
                candidates.append(
                    Candidate(
                        item: EditorCompletionItem(
                            id: "yaml-gha:\(key)",
                            label: key,
                            insertText: key,
                            detail: "GitHub Actions key",
                            kind: "property"
                        ),
                        priority: 110
                    )
                )
            }
        } else if fileName == "project.yml" {
            for key in xcodeGenKeys {
                candidates.append(
                    Candidate(
                        item: EditorCompletionItem(
                            id: "yaml-xg:\(key)",
                            label: key,
                            insertText: key,
                            detail: "XcodeGen key",
                            kind: "property"
                        ),
                        priority: 110
                    )
                )
            }
        }

        for literal in ["true", "false", "null"] {
            candidates.append(
                Candidate(
                    item: EditorCompletionItem(
                        id: "yaml-lit:\(literal)",
                        label: literal,
                        insertText: literal,
                        detail: "YAML literal",
                        kind: "keyword"
                    ),
                    priority: 85
                )
            )
        }

        for key in extractYAMLKeys(from: fullContent) {
            candidates.append(
                Candidate(
                    item: EditorCompletionItem(
                        id: "yaml-doc:\(key)",
                        label: key,
                        insertText: key,
                        detail: "Document key",
                        kind: "property"
                    ),
                    priority: 80
                )
            )
        }

        return EditorCompletionResult(
            replaceLengthUTF16: prefix.utf16.count,
            items: rankAndFilter(candidates: candidates, prefix: prefix, explicitTrigger: explicitTrigger)
        )
    }

    // MARK: - Generic (TOML, Shell, Swift, Rust, Plain Text)

    private static func completeGeneric(
        beforeCursor: String,
        fullContent: String,
        keywords: [String],
        snippets: [(label: String, insertText: String, detail: String)],
        allowHyphenInPrefix: Bool,
        explicitTrigger: Bool
    ) -> EditorCompletionResult {
        let prefix = allowHyphenInPrefix
            ? trailingToken(in: beforeCursor, allowHyphen: true)
            : trailingIdentifier(in: beforeCursor)
        if prefix.isEmpty && !explicitTrigger {
            return EditorCompletionResult(replaceLengthUTF16: 0, items: [])
        }

        var candidates: [Candidate] = []
        for kw in keywords {
            candidates.append(
                Candidate(
                    item: EditorCompletionItem(
                        id: "keyword:\(kw)",
                        label: kw,
                        insertText: kw,
                        detail: "Keyword",
                        kind: "keyword"
                    ),
                    priority: 95
                )
            )
        }
        for snippet in snippets {
            candidates.append(
                Candidate(
                    item: EditorCompletionItem(
                        id: "snippet:\(snippet.label)",
                        label: snippet.label,
                        insertText: snippet.insertText,
                        detail: snippet.detail,
                        kind: "snippet"
                    ),
                    priority: 85
                )
            )
        }
        for ident in extractIdentifiers(from: fullContent) {
            candidates.append(
                Candidate(
                    item: EditorCompletionItem(
                        id: "identifier:\(ident)",
                        label: ident,
                        insertText: ident,
                        detail: "Document symbol",
                        kind: "identifier"
                    ),
                    priority: 80
                )
            )
        }

        return EditorCompletionResult(
            replaceLengthUTF16: prefix.utf16.count,
            items: rankAndFilter(candidates: candidates, prefix: prefix, explicitTrigger: explicitTrigger)
        )
    }

    private static func fallbackCandidates(
        for language: Language,
        content: String,
        filePath: String
    ) -> [Candidate] {
        switch language {
        case let .tsjs(isJSX):
            return tsjsGeneralCandidates(fullContent: content, isJSX: isJSX)
        case let .html(isSVG):
            let tags = isSVG ? (svgTags + htmlAndJSXTags) : htmlAndJSXTags
            let attrs = isSVG ? (svgAttributes + htmlAttributes) : htmlAttributes
            return tags.map {
                Candidate(
                    item: EditorCompletionItem(id: "tag:\($0)", label: $0, insertText: $0, detail: "Tag", kind: "type"),
                    priority: 90
                )
            } + attrs.map {
                Candidate(
                    item: EditorCompletionItem(id: "attr:\($0)", label: $0, insertText: $0, detail: "Attribute", kind: "property"),
                    priority: 85
                )
            }
        case .css:
            return cssProperties.map {
                Candidate(
                    item: EditorCompletionItem(id: "css:\($0)", label: $0, insertText: $0, detail: "CSS property", kind: "property"),
                    priority: 90
                )
            } + cssAtRules.map {
                Candidate(
                    item: EditorCompletionItem(id: "at:\($0)", label: $0, insertText: $0, detail: "CSS at-rule", kind: "keyword"),
                    priority: 85
                )
            }
        case .markdown:
            return markdownSnippets.map {
                Candidate(
                    item: EditorCompletionItem(id: "md:\($0.label)", label: $0.label, insertText: $0.insertText, detail: $0.detail, kind: "snippet"),
                    priority: 90
                )
            }
        case let .json(fileName):
            return jsonSchemaEntries(for: fileName, beforeCursor: content, insideQuotes: true).map {
                Candidate(
                    item: EditorCompletionItem(id: "json:\($0.key)", label: $0.key, insertText: $0.key, detail: $0.detail, kind: $0.kind),
                    priority: 90
                )
            }
        case .yaml:
            return (githubWorkflowKeys + xcodeGenKeys).map {
                Candidate(
                    item: EditorCompletionItem(id: "yaml:\($0)", label: $0, insertText: $0, detail: "YAML key", kind: "property"),
                    priority: 85
                )
            }
        case .toml:
            return tomlKeywords.map {
                Candidate(
                    item: EditorCompletionItem(id: "kw:\($0)", label: $0, insertText: $0, detail: "Keyword", kind: "keyword"),
                    priority: 90
                )
            }
        case .shell:
            return shellKeywords.map {
                Candidate(
                    item: EditorCompletionItem(id: "kw:\($0)", label: $0, insertText: $0, detail: "Keyword", kind: "keyword"),
                    priority: 90
                )
            }
        case .swift:
            return swiftKeywords.map {
                Candidate(
                    item: EditorCompletionItem(id: "kw:\($0)", label: $0, insertText: $0, detail: "Keyword", kind: "keyword"),
                    priority: 90
                )
            }
        case .rust:
            return rustKeywords.map {
                Candidate(
                    item: EditorCompletionItem(id: "kw:\($0)", label: $0, insertText: $0, detail: "Keyword", kind: "keyword"),
                    priority: 90
                )
            }
        case .plainText:
            return extractIdentifiers(from: content).map {
                Candidate(
                    item: EditorCompletionItem(id: "id:\($0)", label: $0, insertText: $0, detail: "Document word", kind: "identifier"),
                    priority: 75
                )
            }
        }
    }

    // MARK: - Ranking & Filtering

    private static func rankAndFilter(
        candidates: [Candidate],
        prefix: String,
        explicitTrigger: Bool
    ) -> [EditorCompletionItem] {
        if prefix.isEmpty && !explicitTrigger {
            return []
        }

        let lowerPrefix = prefix.lowercased()
        struct Scored {
            let item: EditorCompletionItem
            let score: Int
        }

        var bestByLabel: [String: Scored] = [:]
        for candidate in candidates {
            let label = candidate.item.label
            let matchScore: Int
            if prefix.isEmpty {
                matchScore = 100
            } else if label.hasPrefix(prefix) {
                matchScore = 400
            } else if label.lowercased().hasPrefix(lowerPrefix) {
                matchScore = 300
            } else if matchesCamelCaseOrSubsequence(label: label, prefix: prefix) {
                matchScore = 180
            } else {
                continue
            }

            let totalScore = matchScore * 1000 + candidate.priority
            if let existing = bestByLabel[label], existing.score >= totalScore {
                continue
            }
            bestByLabel[label] = Scored(item: candidate.item, score: totalScore)
        }

        let sorted = bestByLabel.values.sorted { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            return lhs.item.label.localizedCaseInsensitiveCompare(rhs.item.label) == .orderedAscending
        }
        return Array(sorted.prefix(maxItems).map(\.item))
    }

    private static func matchesCamelCaseOrSubsequence(label: String, prefix: String) -> Bool {
        guard !prefix.isEmpty else { return true }
        let labelChars = Array(label)
        let prefixChars = Array(prefix)
        guard prefixChars.count <= labelChars.count else { return false }

        // 1. CamelCase / separator initials match (e.g. `cWS` -> `computeWorkspaceScore`, `gtc` -> `grid-template-columns`)
        var initials: [Character] = []
        for idx in labelChars.indices {
            let ch = labelChars[idx]
            if idx == 0 {
                initials.append(ch)
            } else {
                let prev = labelChars[idx - 1]
                if ch.isUppercase || prev == "-" || prev == "_" || prev == "." {
                    initials.append(ch)
                }
            }
        }
        if isSubsequence(prefixChars, of: initials) {
            return true
        }

        // 2. General case-insensitive subsequence match (only when prefix length >= 2 to reduce noise)
        if prefixChars.count >= 2 {
            return isSubsequence(prefixChars, of: labelChars)
        }
        return false
    }

    private static func isSubsequence(_ needle: [Character], of haystack: [Character]) -> Bool {
        var ni = 0
        for ch in haystack where ni < needle.count {
            if ch.lowercased() == needle[ni].lowercased() {
                ni += 1
            }
        }
        return ni == needle.count
    }

    // MARK: - Context Extractors

    private static func currentLine(in beforeCursor: String) -> String {
        if let lastNewline = beforeCursor.lastIndex(of: "\n") {
            return String(beforeCursor[beforeCursor.index(after: lastNewline)...])
        }
        return beforeCursor
    }

    private static func trailingIdentifier(in text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars.reversed() {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "$" {
                result.unicodeScalars.insert(scalar, at: result.unicodeScalars.startIndex)
            } else {
                break
            }
        }
        return result
    }

    private static func trailingToken(in text: String, allowHyphen: Bool) -> String {
        var result = ""
        for scalar in text.unicodeScalars.reversed() {
            if CharacterSet.alphanumerics.contains(scalar)
                || scalar == "_"
                || scalar == "$"
                || (allowHyphen && scalar == "-")
            {
                result.unicodeScalars.insert(scalar, at: result.unicodeScalars.startIndex)
            } else {
                break
            }
        }
        return result
    }

    private static func trailingWindow(of text: String, maxUTF16Length: Int) -> String {
        let ns = text as NSString
        if ns.length <= maxUTF16Length {
            return text
        }
        return ns.substring(from: ns.length - maxUTF16Length)
    }

    private static func extractMemberAccess(in linePrefix: String) -> (receiver: String, memberPrefix: String)? {
        // Match `receiver.memberPrefix` where receiver can be dotted (e.g. `import.meta.` or `ssr.siteConfig.`)
        let ns = linePrefix as NSString
        guard let match = memberAccessRegex.firstMatch(in: linePrefix, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let receiver = ns.substring(with: match.range(at: 1))
        let memberRange = match.range(at: 2)
        let memberPrefix = memberRange.location != NSNotFound ? ns.substring(with: memberRange) : ""
        // Avoid triggering on numeric decimals like `12.` (already excluded by `[A-Za-z_$]` start)
        return (receiver, memberPrefix)
    }

    private static func extractJSXTagPrefix(in beforeCursor: String) -> (prefix: String, isJSXOpenPosition: Bool)? {
        let window = trailingWindow(of: beforeCursor, maxUTF16Length: maxLineContextWindowUTF16)
        let ns = window as NSString
        guard let match = jsxTagPrefixRegex.firstMatch(in: window, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let tagStartLoc = match.range.location
        if tagStartLoc > 0 {
            let prevChar = ns.substring(with: NSRange(location: tagStartLoc - 1, length: 1))
            if prevChar == "<" { return nil }
        }
        let prefixRange = match.range(at: 1)
        let prefix = prefixRange.location != NSNotFound ? ns.substring(with: prefixRange) : ""

        let beforeLT = ns.substring(to: tagStartLoc).trimmingCharacters(in: .whitespacesAndNewlines)
        let isJSXOpenPosition = beforeLT.isEmpty
            || beforeLT.hasSuffix("return")
            || beforeLT.hasSuffix("(")
            || beforeLT.hasSuffix("{")
            || beforeLT.hasSuffix("[")
            || beforeLT.hasSuffix("=")
            || beforeLT.hasSuffix(",")
            || beforeLT.hasSuffix("=>")
            || beforeLT.hasSuffix(">")
            || beforeLT.hasSuffix("?")
            || beforeLT.hasSuffix(":")
            || beforeLT.hasSuffix("&&")
            || beforeLT.hasSuffix("||")

        return (prefix, isJSXOpenPosition)
    }

    private static func extractHTMLTagPrefix(in linePrefix: String) -> String? {
        let ns = linePrefix as NSString
        guard let match = htmlTagPrefixRegex.firstMatch(in: linePrefix, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let prefixRange = match.range(at: 1)
        return prefixRange.location != NSNotFound ? ns.substring(with: prefixRange) : ""
    }

    private static func isInsideOpenHTMLOrJSXTag(_ beforeCursor: String) -> Bool {
        // Walk a bounded trailing window to see if `<TagName ` precedes `>` without being inside quotes or JSX `{...}`
        let window = trailingWindow(of: beforeCursor, maxUTF16Length: maxTagContextWindowUTF16)
        var braceDepth = 0
        var inSingle = false
        var inDouble = false
        let chars = Array(window)
        var i = 0
        var insideTag = false

        while i < chars.count {
            let c = chars[i]
            if inSingle {
                if c == "\\" { i += 2; continue }
                if c == "'" { inSingle = false }
            } else if inDouble {
                if c == "\\" { i += 2; continue }
                if c == "\"" { inDouble = false }
            } else {
                if c == "'" { inSingle = true }
                else if c == "\"" { inDouble = true }
                else if insideTag {
                    if c == "{" { braceDepth += 1 }
                    else if c == "}" { braceDepth = max(0, braceDepth - 1) }
                    else if c == ">" && braceDepth == 0 { insideTag = false }
                } else if c == "<", i + 1 < chars.count, (chars[i + 1].isLetter || chars[i + 1] == "_") {
                    insideTag = true
                    braceDepth = 0
                }
            }
            i += 1
        }
        return insideTag && !inSingle && !inDouble && braceDepth == 0
    }

    private static func extractClassAttributeToken(in linePrefix: String) -> String? {
        let ns = linePrefix as NSString
        guard let match = classAttributeRegex.firstMatch(in: linePrefix, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let value = ns.substring(with: match.range(at: 2))
        var token = ""
        for ch in value.reversed() {
            if ch.isWhitespace { break }
            token.insert(ch, at: token.startIndex)
        }
        return token
    }

    private static func extractCSSVarArgumentPrefix(in linePrefix: String) -> String? {
        let ns = linePrefix as NSString
        guard let match = cssVarArgumentRegex.firstMatch(in: linePrefix, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let range = match.range(at: 1)
        return range.location != NSNotFound ? ns.substring(with: range) : ""
    }

    private static func extractCSSPropertyValueContext(in linePrefix: String) -> (property: String, valuePrefix: String)? {
        let ns = linePrefix as NSString
        guard let match = cssPropertyValueRegex.firstMatch(in: linePrefix, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let prop = ns.substring(with: match.range(at: 1)).lowercased()
        let rawVal = ns.substring(with: match.range(at: 2))
        var token = ""
        for ch in rawVal.reversed() {
            if ch.isWhitespace || ch == "," || ch == "(" { break }
            token.insert(ch, at: token.startIndex)
        }
        return (prop, token)
    }

    private static func extractCSSTokenPrefix(in linePrefix: String) -> String {
        var token = ""
        for scalar in linePrefix.unicodeScalars.reversed() {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" || scalar == "@" {
                token.unicodeScalars.insert(scalar, at: token.unicodeScalars.startIndex)
            } else {
                break
            }
        }
        return token
    }

    private static func extractMarkdownStructuralPrefix(in linePrefix: String) -> String? {
        let trimmed = linePrefix.drop(while: { $0 == " " || $0 == "\t" })
        if trimmed.hasPrefix("> [!") || trimmed.hasPrefix("> [") || trimmed == ">" {
            return String(trimmed)
        }
        if trimmed.hasPrefix("```") && !trimmed.dropFirst(3).contains(" ") {
            return String(trimmed)
        }
        if trimmed.hasPrefix("#") && !trimmed.contains(" ") {
            return String(trimmed)
        }
        if trimmed.hasPrefix("- [") && trimmed.count <= 6 {
            return String(trimmed)
        }
        if trimmed.hasPrefix("![") && !trimmed.contains(")") {
            return String(trimmed)
        }
        return nil
    }

    private static func extractJSONStringPrefix(in linePrefix: String) -> String? {
        // Check if cursor is inside an unclosed `"..."` on `linePrefix`.
        let chars = Array(linePrefix)
        var inString = false
        var stringStart = 0
        var i = 0
        while i < chars.count {
            if inString {
                if chars[i] == "\\" {
                    i += 2
                    continue
                }
                if chars[i] == "\"" {
                    inString = false
                }
            } else if chars[i] == "\"" {
                inString = true
                stringStart = i + 1
            }
            i += 1
        }
        guard inString else { return nil }
        return String(chars[stringStart...])
    }

    // MARK: - Document Symbol Extractors

    private static func extractIdentifiers(from content: String) -> [String] {
        let ns = content as NSString
        let matches = identifiersRegex.matches(in: content, range: NSRange(location: 0, length: ns.length))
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

    private static func extractCapitalizedIdentifiers(from content: String) -> [String] {
        extractIdentifiers(from: content).filter { ident in
            guard let first = ident.first else { return false }
            return first.isUppercase
        }
    }

    private static func extractDocumentMembers(forReceiver receiver: String, in content: String) -> [String] {
        let needle = "\(receiver)."
        var seen = Set<String>()
        var result: [String] = []
        var searchStart = content.startIndex

        while searchStart < content.endIndex,
              let range = content.range(of: needle, range: searchStart..<content.endIndex)
        {
            searchStart = range.upperBound
            // Verify receiver boundary isn't part of a longer identifier (e.g. `myssr.` when receiver is `ssr`)
            if range.lowerBound > content.startIndex {
                let before = content[content.index(before: range.lowerBound)]
                if before.isLetter || before.isNumber || before == "_" || before == "$" {
                    continue
                }
            }
            let idx = range.upperBound
            guard idx < content.endIndex else { break }
            let first = content[idx]
            guard first.isLetter || first == "_" || first == "$" else { continue }
            var end = content.index(after: idx)
            while end < content.endIndex {
                let c = content[end]
                if c.isLetter || c.isNumber || c == "_" || c == "$" {
                    end = content.index(after: end)
                } else {
                    break
                }
            }
            let member = String(content[idx..<end])
            if seen.insert(member).inserted {
                result.append(member)
                if result.count >= 100 { break }
            }
        }
        return result
    }

    private static func extractDocumentClassNames(from content: String) -> [String] {
        let ns = content as NSString
        let matches = documentClassNamesRegex.matches(in: content, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var result: [String] = []
        for match in matches {
            let raw = ns.substring(with: match.range(at: 1))
            for token in raw.split(whereSeparator: { $0.isWhitespace }) {
                let str = String(token)
                if seen.insert(str).inserted {
                    result.append(str)
                    if result.count >= 150 { return result }
                }
            }
        }
        return result
    }

    private static func extractCSSCustomProperties(from content: String) -> [String] {
        let ns = content as NSString
        let matches = cssCustomPropertiesRegex.matches(in: content, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var result: [String] = []
        for match in matches {
            let token = ns.substring(with: match.range)
            if seen.insert(token).inserted {
                result.append(token)
                if result.count >= 150 { break }
            }
        }
        return result
    }

    private static func extractJSONKeys(from content: String) -> [String] {
        let ns = content as NSString
        let matches = jsonKeysRegex.matches(in: content, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var result: [String] = []
        for match in matches {
            let key = ns.substring(with: match.range(at: 1))
            if seen.insert(key).inserted {
                result.append(key)
                if result.count >= 150 { break }
            }
        }
        return result
    }

    private static func extractYAMLKeys(from content: String) -> [String] {
        let ns = content as NSString
        let matches = yamlKeysRegex.matches(in: content, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var result: [String] = []
        for match in matches {
            let key = ns.substring(with: match.range(at: 1))
            if seen.insert(key).inserted {
                result.append(key)
                if result.count >= 150 { break }
            }
        }
        return result
    }

    // MARK: - Sandbox-Safe Workspace Sibling Import Resolution

    private struct ExportedSymbol {
        let name: String
        let specifier: String
    }

    private static func resolveRelativeImportExports(
        in content: String,
        filePath: String,
        workspaceRoot: String
    ) -> [ExportedSymbol] {
        guard let canonicalRoot = canonicalPath(for: workspaceRoot) else { return [] }
        let ns = content as NSString
        let matches = relativeImportRegex.matches(in: content, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return [] }

        let importerDir = URL(fileURLWithPath: filePath).deletingLastPathComponent().path
        var visitedFiles = Set<String>()
        var results: [ExportedSymbol] = []
        var seenSymbols = Set<String>()

        for match in matches {
            if visitedFiles.count >= maxSiblingImportFiles { break }
            let specifier = ns.substring(with: match.range(at: 1))
            guard let resolvedPath = resolveSafeSiblingFile(
                specifier: specifier,
                importerDir: importerDir,
                canonicalRoot: canonicalRoot
            ) else {
                continue
            }
            guard visitedFiles.insert(resolvedPath).inserted else { continue }
            guard let siblingContent = readSmallUTF8File(at: resolvedPath) else { continue }
            for name in extractExportedSymbolNames(from: siblingContent) {
                if seenSymbols.insert("\(specifier):\(name)").inserted {
                    results.append(ExportedSymbol(name: name, specifier: specifier))
                }
            }
        }
        return results
    }

    private static func resolveSafeSiblingFile(
        specifier: String,
        importerDir: String,
        canonicalRoot: String
    ) -> String? {
        let basePath = (importerDir as NSString).appendingPathComponent(specifier)
        let candidateExtensions = ["", ".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs"]
        var candidatePaths = candidateExtensions.map { basePath + $0 }
        candidatePaths.append(contentsOf: [
            (basePath as NSString).appendingPathComponent("index.ts"),
            (basePath as NSString).appendingPathComponent("index.tsx"),
            (basePath as NSString).appendingPathComponent("index.js"),
        ])

        for candidate in candidatePaths {
            var fileStat = stat()
            guard lstat(candidate, &fileStat) == 0 else { continue }
            guard let resolved = canonicalPath(for: candidate),
                  isPath(resolved, insideRoot: canonicalRoot)
            else {
                // Reject symlinks escaping workspaceRoot.
                continue
            }
            var targetStat = stat()
            guard stat(resolved, &targetStat) == 0,
                  (targetStat.st_mode & S_IFMT) == S_IFREG
            else {
                continue
            }
            return resolved
        }
        return nil
    }

    private static func readSmallUTF8File(at path: String) -> String? {
        var st = stat()
        guard stat(path, &st) == 0, st.st_size >= 0, st.st_size <= maxSiblingImportBytes else {
            return nil
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: [.mappedIfSafe]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func extractExportedSymbolNames(from source: String) -> [String] {
        var names: [String] = []
        var seen = Set<String>()
        let ns = source as NSString

        for match in exportDeclRegex.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
            let name = ns.substring(with: match.range(at: 1))
            if seen.insert(name).inserted { names.append(name) }
        }

        for match in exportBraceRegex.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
            let inner = ns.substring(with: match.range(at: 1))
            for part in inner.split(separator: ",") {
                var tokens = part.trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(whereSeparator: { $0.isWhitespace })
                    .map(String.init)
                if tokens.first == "type" {
                    tokens.removeFirst()
                }
                guard let exportedName = tokens.last, !exportedName.isEmpty else { continue }
                if seen.insert(exportedName).inserted { names.append(exportedName) }
            }
        }

        return names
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

    // MARK: - JSON Schema Context

    private static func jsonSchemaEntries(
        for fileName: String,
        beforeCursor: String,
        insideQuotes: Bool
    ) -> [(key: String, detail: String, kind: String)] {
        if fileName == "package.json" {
            if isInsideJSONSection(named: "scripts", beforeCursor: beforeCursor) {
                return [
                    ("dev", "Start dev server", "property"),
                    ("build", "Build project", "property"),
                    ("start", "Start production server", "property"),
                    ("test", "Run tests", "property"),
                    ("lint", "Run linter", "property"),
                    ("typecheck", "Run TypeScript check", "property"),
                    ("preview", "Preview build", "property"),
                    ("format", "Format codebase", "property"),
                ]
            }
            return [
                ("name", "Package name", "property"),
                ("version", "SemVer version", "property"),
                ("private", "Prevent npm publish", "property"),
                ("type", "Module format (\"module\" | \"commonjs\")", "property"),
                ("description", "Package description", "property"),
                ("scripts", "NPM / Bun scripts", "property"),
                ("dependencies", "Runtime dependencies", "property"),
                ("devDependencies", "Development dependencies", "property"),
                ("peerDependencies", "Peer dependencies", "property"),
                ("exports", "Package entry exports", "property"),
                ("main", "CommonJS entry point", "property"),
                ("module", "ESM entry point", "property"),
                ("types", "TypeScript declaration entry", "property"),
                ("workspaces", "Monorepo workspace globs", "property"),
                ("engines", "Node / Bun engine constraints", "property"),
                ("license", "SPDX license identifier", "property"),
            ]
        }

        if fileName.hasPrefix("tsconfig") || fileName.hasPrefix("jsconfig") {
            if isInsideJSONSection(named: "compilerOptions", beforeCursor: beforeCursor) {
                var entries: [(key: String, detail: String, kind: String)] = [
                    ("target", "ECMAScript target version", "property"),
                    ("module", "Module code generation", "property"),
                    ("moduleResolution", "Module resolution strategy", "property"),
                    ("jsx", "JSX emit mode", "property"),
                    ("strict", "Enable all strict type checks", "property"),
                    ("esModuleInterop", "CommonJS/ESM interop", "property"),
                    ("skipLibCheck", "Skip .d.ts type checking", "property"),
                    ("forceConsistentCasingInFileNames", "Enforce file casing", "property"),
                    ("resolveJsonModule", "Allow importing .json files", "property"),
                    ("isolatedModules", "Ensure single-file transpile safety", "property"),
                    ("verbatimModuleSyntax", "Preserve explicit type imports", "property"),
                    ("noEmit", "Do not emit JS output", "property"),
                    ("baseUrl", "Base directory for non-relative imports", "property"),
                    ("paths", "Path mapping aliases", "property"),
                    ("types", "Ambient @types packages", "property"),
                    ("lib", "Standard library declarations", "property"),
                    ("outDir", "Output directory", "property"),
                    ("rootDir", "Root source directory", "property"),
                    ("allowJs", "Allow JavaScript files", "property"),
                    ("checkJs", "Type-check JavaScript files", "property"),
                ]
                if insideQuotes {
                    let quoteValues: [(key: String, detail: String, kind: String)] = [
                        ("ESNext", "Compiler target / module", "value"),
                        ("ES2022", "Compiler target", "value"),
                        ("Bundler", "Modern bundler moduleResolution", "value"),
                        ("NodeNext", "Node ESM moduleResolution", "value"),
                        ("react-jsx", "React 17+ JSX transform", "value"),
                        ("react-jsxdev", "React dev JSX transform", "value"),
                        ("preserve", "Keep JSX in output", "value"),
                    ]
                    entries.append(contentsOf: quoteValues)
                }
                return entries
            }
            return [
                ("compilerOptions", "TypeScript compiler options", "property"),
                ("include", "Files/globs to include", "property"),
                ("exclude", "Files/globs to exclude", "property"),
                ("extends", "Base config path", "property"),
                ("references", "Project references", "property"),
                ("files", "Explicit file list", "property"),
            ]
        }

        if fileName == "vercel.json" {
            return [
                ("buildCommand", "Custom build command", "property"),
                ("devCommand", "Custom dev command", "property"),
                ("installCommand", "Custom install command", "property"),
                ("outputDirectory", "Build output directory", "property"),
                ("framework", "Detected framework preset", "property"),
                ("rewrites", "URL rewrite rules", "property"),
                ("redirects", "URL redirect rules", "property"),
                ("headers", "Custom response headers", "property"),
                ("crons", "Scheduled cron jobs", "property"),
                ("regions", "Deployment regions", "property"),
            ]
        }

        return []
    }

    private static func isInsideJSONSection(named sectionName: String, beforeCursor: String) -> Bool {
        guard let keyRange = beforeCursor.range(of: "\"\(sectionName)\"", options: .backwards) else {
            return false
        }
        let tail = beforeCursor[keyRange.upperBound...]
        var depth = 0
        var sawOpen = false
        for ch in tail {
            if ch == "{" {
                depth += 1
                sawOpen = true
            } else if ch == "}" {
                depth -= 1
                if sawOpen && depth <= 0 {
                    return false
                }
            }
        }
        return sawOpen && depth > 0
    }

    // MARK: - Language Catalogs

    private static let tsjsKeywords: [String] = [
        "any", "as", "async", "await", "bigint", "boolean", "break", "case", "catch",
        "class", "const", "continue", "debugger", "default", "delete", "do", "else",
        "enum", "export", "extends", "false", "finally", "for", "from", "function", "if",
        "implements", "import", "import type", "in", "infer", "instanceof", "interface",
        "keyof", "let", "never", "new", "null", "number", "object", "of", "override",
        "private", "protected", "public", "readonly", "return", "satisfies", "static",
        "string", "super", "switch", "symbol", "this", "throw", "true", "try", "type",
        "typeof", "undefined", "unknown", "using", "var", "void", "while", "yield",
    ]

    private static let tsUtilityTypes: [String] = [
        "Array", "Awaited", "Exclude", "Extract", "Map", "NonNullable", "Omit",
        "Parameters", "Partial", "Pick", "Promise", "Readonly", "ReadonlyArray",
        "Record", "Required", "ReturnType", "Set", "WeakMap", "WeakSet",
    ]

    private static let reactHooks: [String] = [
        "useCallback", "useContext", "useDeferredValue", "useEffect", "useId",
        "useImperativeHandle", "useLayoutEffect", "useMemo", "useReducer", "useRef",
        "useState", "useSyncExternalStore", "useTransition",
    ]

    private static let tsjsSnippets: [(label: String, insertText: String, detail: String)] = [
        ("clg", "console.log()", "Snippet: console.log"),
        ("fn", "function name() {\n  \n}", "Snippet: function declaration"),
        ("afn", "async function name() {\n  \n}", "Snippet: async function"),
        ("imp", "import {  } from '';", "Snippet: ES import"),
        ("impt", "import type {  } from '';", "Snippet: Type-only import"),
        ("tryc", "try {\n  \n} catch (error) {\n  \n}", "Snippet: try/catch block"),
        ("expfn", "export function name() {\n  \n}", "Snippet: exported function"),
    ]

    private struct MemberSpec {
        let name: String
        let kind: String
    }

    private static let builtInReceiverMembers: [String: [MemberSpec]] = [
        "console": [
            MemberSpec(name: "log", kind: "function"),
            MemberSpec(name: "warn", kind: "function"),
            MemberSpec(name: "error", kind: "function"),
            MemberSpec(name: "info", kind: "function"),
            MemberSpec(name: "debug", kind: "function"),
            MemberSpec(name: "table", kind: "function"),
            MemberSpec(name: "time", kind: "function"),
            MemberSpec(name: "timeEnd", kind: "function"),
            MemberSpec(name: "dir", kind: "function"),
            MemberSpec(name: "assert", kind: "function"),
            MemberSpec(name: "clear", kind: "function"),
            MemberSpec(name: "count", kind: "function"),
            MemberSpec(name: "group", kind: "function"),
            MemberSpec(name: "groupEnd", kind: "function"),
        ],
        "Object": [
            MemberSpec(name: "keys", kind: "function"),
            MemberSpec(name: "values", kind: "function"),
            MemberSpec(name: "entries", kind: "function"),
            MemberSpec(name: "fromEntries", kind: "function"),
            MemberSpec(name: "assign", kind: "function"),
            MemberSpec(name: "freeze", kind: "function"),
            MemberSpec(name: "hasOwn", kind: "function"),
            MemberSpec(name: "groupBy", kind: "function"),
        ],
        "Array": [
            MemberSpec(name: "isArray", kind: "function"),
            MemberSpec(name: "from", kind: "function"),
            MemberSpec(name: "fromAsync", kind: "function"),
            MemberSpec(name: "of", kind: "function"),
        ],
        "JSON": [
            MemberSpec(name: "parse", kind: "function"),
            MemberSpec(name: "stringify", kind: "function"),
        ],
        "Math": [
            MemberSpec(name: "min", kind: "function"),
            MemberSpec(name: "max", kind: "function"),
            MemberSpec(name: "round", kind: "function"),
            MemberSpec(name: "floor", kind: "function"),
            MemberSpec(name: "ceil", kind: "function"),
            MemberSpec(name: "abs", kind: "function"),
            MemberSpec(name: "random", kind: "function"),
            MemberSpec(name: "trunc", kind: "function"),
            MemberSpec(name: "PI", kind: "property"),
        ],
        "Promise": [
            MemberSpec(name: "all", kind: "function"),
            MemberSpec(name: "allSettled", kind: "function"),
            MemberSpec(name: "race", kind: "function"),
            MemberSpec(name: "any", kind: "function"),
            MemberSpec(name: "resolve", kind: "function"),
            MemberSpec(name: "reject", kind: "function"),
            MemberSpec(name: "withResolvers", kind: "function"),
        ],
        "Number": [
            MemberSpec(name: "isFinite", kind: "function"),
            MemberSpec(name: "isInteger", kind: "function"),
            MemberSpec(name: "isNaN", kind: "function"),
            MemberSpec(name: "parseInt", kind: "function"),
            MemberSpec(name: "parseFloat", kind: "function"),
        ],
        "String": [
            MemberSpec(name: "fromCharCode", kind: "function"),
            MemberSpec(name: "fromCodePoint", kind: "function"),
            MemberSpec(name: "raw", kind: "function"),
        ],
        "document": [
            MemberSpec(name: "querySelector", kind: "function"),
            MemberSpec(name: "querySelectorAll", kind: "function"),
            MemberSpec(name: "getElementById", kind: "function"),
            MemberSpec(name: "createElement", kind: "function"),
            MemberSpec(name: "addEventListener", kind: "function"),
            MemberSpec(name: "body", kind: "property"),
            MemberSpec(name: "head", kind: "property"),
            MemberSpec(name: "documentElement", kind: "property"),
            MemberSpec(name: "title", kind: "property"),
        ],
        "window": [
            MemberSpec(name: "addEventListener", kind: "function"),
            MemberSpec(name: "removeEventListener", kind: "function"),
            MemberSpec(name: "location", kind: "property"),
            MemberSpec(name: "history", kind: "property"),
            MemberSpec(name: "navigator", kind: "property"),
            MemberSpec(name: "localStorage", kind: "property"),
            MemberSpec(name: "matchMedia", kind: "function"),
            MemberSpec(name: "requestAnimationFrame", kind: "function"),
        ],
        "process": [
            MemberSpec(name: "env", kind: "property"),
            MemberSpec(name: "argv", kind: "property"),
            MemberSpec(name: "cwd", kind: "function"),
            MemberSpec(name: "exit", kind: "function"),
            MemberSpec(name: "platform", kind: "property"),
        ],
        "Bun": [
            MemberSpec(name: "serve", kind: "function"),
            MemberSpec(name: "file", kind: "function"),
            MemberSpec(name: "write", kind: "function"),
            MemberSpec(name: "spawn", kind: "function"),
            MemberSpec(name: "env", kind: "property"),
            MemberSpec(name: "version", kind: "property"),
        ],
        "import.meta": [
            MemberSpec(name: "url", kind: "property"),
            MemberSpec(name: "env", kind: "property"),
            MemberSpec(name: "hot", kind: "property"),
            MemberSpec(name: "dirname", kind: "property"),
            MemberSpec(name: "filename", kind: "property"),
            MemberSpec(name: "resolve", kind: "function"),
        ],
    ]

    private static let commonPrototypeMembers: [(name: String, kind: String, detail: String)] = [
        ("map", "function", "Array.prototype.map"),
        ("filter", "function", "Array.prototype.filter"),
        ("reduce", "function", "Array.prototype.reduce"),
        ("forEach", "function", "Array.prototype.forEach"),
        ("find", "function", "Array.prototype.find"),
        ("some", "function", "Array.prototype.some"),
        ("every", "function", "Array.prototype.every"),
        ("includes", "function", "Includes element/substring"),
        ("flatMap", "function", "Array.prototype.flatMap"),
        ("sort", "function", "Array.prototype.sort"),
        ("slice", "function", "Slice range"),
        ("join", "function", "Array.prototype.join"),
        ("split", "function", "String.prototype.split"),
        ("trim", "function", "String.prototype.trim"),
        ("replace", "function", "String.prototype.replace"),
        ("startsWith", "function", "String.prototype.startsWith"),
        ("endsWith", "function", "String.prototype.endsWith"),
        ("length", "property", "Collection / string length"),
        ("push", "function", "Array.prototype.push"),
        ("then", "function", "Promise.prototype.then"),
        ("catch", "function", "Promise.prototype.catch"),
        ("finally", "function", "Promise.prototype.finally"),
    ]

    private static let htmlAndJSXTags: [String] = [
        "div", "span", "section", "header", "footer", "main", "nav", "article", "aside",
        "h1", "h2", "h3", "h4", "h5", "h6", "p", "a", "button", "input", "textarea",
        "select", "option", "label", "form", "ul", "ol", "li", "img", "picture", "source",
        "svg", "path", "table", "thead", "tbody", "tr", "th", "td", "code", "pre",
        "strong", "em", "br", "hr", "dialog", "details", "summary", "template", "slot",
        "link", "meta", "script", "style", "Fragment", "StrictMode", "Suspense",
    ]

    private static let svgTags: [String] = [
        "svg", "g", "path", "circle", "rect", "line", "polyline", "polygon",
        "ellipse", "text", "tspan", "defs", "linearGradient", "radialGradient",
        "stop", "clipPath", "mask", "use", "symbol",
    ]

    private static let reactHTMLAttributes: [String] = [
        "className", "onClick", "onChange", "onSubmit", "onInput", "onKeyDown",
        "onKeyUp", "onFocus", "onBlur", "style", "key", "ref", "id", "href",
        "target", "rel", "src", "alt", "type", "value", "defaultValue", "placeholder",
        "name", "disabled", "readOnly", "required", "checked", "aria-label",
        "aria-hidden", "aria-expanded", "aria-describedby", "role", "tabIndex",
        "data-testid", "children", "dangerouslySetInnerHTML",
    ]

    private static let htmlAttributes: [String] = [
        "class", "id", "style", "href", "target", "rel", "src", "alt", "type",
        "value", "placeholder", "name", "disabled", "readonly", "required",
        "checked", "aria-label", "aria-hidden", "aria-expanded", "role", "tabindex",
        "data-testid", "title", "lang", "charset", "content", "media", "loading",
    ]

    private static let svgAttributes: [String] = [
        "viewBox", "fill", "stroke", "stroke-width", "stroke-linecap",
        "stroke-linejoin", "d", "cx", "cy", "r", "rx", "ry", "x", "y",
        "x1", "y1", "x2", "y2", "width", "height", "xmlns", "opacity", "transform",
    ]

    private static let tailwindUtilities: [String] = [
        "flex", "inline-flex", "flex-col", "flex-row", "flex-wrap", "flex-1",
        "items-center", "items-start", "items-end", "justify-between", "justify-center",
        "justify-start", "justify-end", "grid", "grid-cols-2", "grid-cols-3",
        "gap-2", "gap-3", "gap-4", "gap-6", "p-2", "p-4", "p-6", "px-3", "px-4",
        "py-2", "py-3", "m-0", "mx-auto", "my-4", "mt-2", "mb-4", "rounded",
        "rounded-md", "rounded-lg", "rounded-xl", "rounded-full", "border",
        "border-b", "shadow-sm", "shadow-md", "text-xs", "text-sm", "text-base",
        "text-lg", "text-xl", "font-medium", "font-semibold", "font-bold",
        "leading-relaxed", "w-full", "h-full", "min-h-screen", "max-w-3xl",
        "max-w-5xl", "relative", "absolute", "fixed", "inset-0", "overflow-hidden",
        "transition-colors", "cursor-pointer", "hover:", "dark:", "focus:",
    ]

    private static let htmlSnippets: [(label: String, insertText: String, detail: String)] = [
        ("html:5", "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n  <meta charset=\"UTF-8\" />\n  <meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0\" />\n  <title>Document</title>\n</head>\n<body>\n  \n</body>\n</html>", "HTML5 boilerplate"),
        ("comment", "<!--  -->", "HTML comment"),
    ]

    private static let cssAtRules: [String] = [
        "@import", "@theme", "@media", "@layer", "@keyframes", "@apply",
        "@supports", "@font-face", "@container", "@property",
    ]

    private static let cssProperties: [String] = [
        "align-content", "align-items", "align-self", "animation", "aspect-ratio",
        "backdrop-filter", "background", "background-clip", "background-color",
        "background-image", "border", "border-bottom", "border-color", "border-radius",
        "box-shadow", "box-sizing", "color", "color-scheme", "column-gap", "cursor",
        "display", "flex", "flex-basis", "flex-direction", "flex-grow", "flex-shrink",
        "flex-wrap", "font-family", "font-size", "font-weight", "gap", "grid-area",
        "grid-template-columns", "grid-template-rows", "height", "inset",
        "justify-content", "justify-items", "left", "letter-spacing", "line-height",
        "margin", "margin-bottom", "margin-left", "margin-right", "margin-top",
        "max-height", "max-width", "min-height", "min-width", "opacity", "overflow",
        "overflow-x", "overflow-y", "padding", "padding-bottom", "padding-left",
        "padding-right", "padding-top", "place-items", "pointer-events", "position",
        "right", "row-gap", "text-align", "text-decoration", "top", "transform",
        "transition", "user-select", "visibility", "white-space", "width", "z-index",
    ]

    private static let cssPropertyValues: [String: [String]] = [
        "display": ["flex", "inline-flex", "grid", "inline-grid", "block", "inline-block", "inline", "none", "contents"],
        "position": ["relative", "absolute", "fixed", "sticky", "static"],
        "justify-content": ["space-between", "center", "flex-start", "flex-end", "space-around", "space-evenly", "stretch"],
        "align-items": ["center", "flex-start", "flex-end", "stretch", "baseline"],
        "flex-direction": ["row", "column", "row-reverse", "column-reverse"],
        "flex-wrap": ["nowrap", "wrap", "wrap-reverse"],
        "cursor": ["pointer", "default", "text", "not-allowed", "grab", "grabbing", "move"],
        "color-scheme": ["light dark", "dark", "light"],
        "overflow": ["hidden", "auto", "scroll", "visible", "clip"],
        "text-align": ["left", "center", "right", "justify", "start", "end"],
        "font-weight": ["400", "500", "600", "700", "normal", "bold"],
        "box-sizing": ["border-box", "content-box"],
        "white-space": ["nowrap", "normal", "pre", "pre-wrap", "pre-line"],
        "pointer-events": ["none", "auto"],
        "visibility": ["visible", "hidden", "collapse"],
    ]

    private static let markdownSnippets: [(label: String, insertText: String, detail: String)] = [
        ("> [!NOTE]", "> [!NOTE]\n> ", "GitHub Note Alert"),
        ("> [!TIP]", "> [!TIP]\n> ", "GitHub Tip Alert"),
        ("> [!WARNING]", "> [!WARNING]\n> ", "GitHub Warning Alert"),
        ("> [!IMPORTANT]", "> [!IMPORTANT]\n> ", "GitHub Important Alert"),
        ("> [!CAUTION]", "> [!CAUTION]\n> ", "GitHub Caution Alert"),
        ("```ts", "```ts\n\n```", "TypeScript fenced code block"),
        ("```tsx", "```tsx\n\n```", "TSX fenced code block"),
        ("```bash", "```bash\n\n```", "Bash fenced code block"),
        ("```json", "```json\n\n```", "JSON fenced code block"),
        ("```yaml", "```yaml\n\n```", "YAML fenced code block"),
        ("# ", "# ", "Heading 1"),
        ("## ", "## ", "Heading 2"),
        ("### ", "### ", "Heading 3"),
        ("- [ ] ", "- [ ] ", "Task list item"),
        ("[text](url)", "[text](url)", "Markdown link"),
        ("![alt](url)", "![alt](url)", "Markdown image"),
        ("table", "| Column 1 | Column 2 |\n| --- | --- |\n| Value 1 | Value 2 |", "Markdown table"),
    ]

    private static let githubWorkflowKeys: [String] = [
        "name", "on", "push", "pull_request", "workflow_dispatch", "schedule",
        "permissions", "concurrency", "env", "jobs", "runs-on", "needs", "if",
        "strategy", "matrix", "steps", "uses", "with", "run", "shell",
        "working-directory", "timeout-minutes", "continue-on-error", "outputs",
    ]

    private static let xcodeGenKeys: [String] = [
        "name", "options", "bundleIdPrefix", "deploymentTarget", "packages",
        "targets", "type", "platform", "sources", "dependencies", "settings",
        "base", "info", "entitlements", "schemes", "configFiles",
    ]

    private static let tomlKeywords: [String] = [
        "true", "false", "package", "dependencies", "dev-dependencies", "workspace",
        "features", "bin", "lib", "name", "version", "edition", "path", "git", "branch",
    ]

    private static let tomlSnippets: [(label: String, insertText: String, detail: String)] = [
        ("[package]", "[package]\nname = \"\"\nversion = \"0.1.0\"", "TOML package section"),
        ("[dependencies]", "[dependencies]\n", "TOML dependencies section"),
    ]

    private static let shellKeywords: [String] = [
        "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while",
        "until", "case", "esac", "function", "local", "export", "readonly",
        "return", "exit", "set", "unset", "shift", "echo", "printf", "cd", "pwd",
        "mkdir", "rm", "cp", "mv", "grep", "rg", "sed", "awk", "curl", "git",
    ]

    private static let shellSnippets: [(label: String, insertText: String, detail: String)] = [
        ("shebang", "#!/usr/bin/env bash\nset -euo pipefail\n", "Bash strict header"),
        ("if", "if [[  ]]; then\n  \nfi", "Bash if block"),
    ]

    private static let swiftKeywords: [String] = [
        "actor", "async", "await", "Binding", "class", "deinit", "else", "enum",
        "extension", "false", "fileprivate", "for", "func", "guard", "if", "import",
        "in", "init", "internal", "let", "MainActor", "nil", "override", "private",
        "protocol", "public", "return", "self", "Self", "Sendable", "State", "static",
        "struct", "switch", "throw", "throws", "true", "try", "var", "View", "where",
        "while",
    ]

    private static let swiftSnippets: [(label: String, insertText: String, detail: String)] = [
        ("guard", "guard  else {\n    return\n}", "Swift guard statement"),
        ("func", "func name() {\n    \n}", "Swift function"),
    ]

    private static let rustKeywords: [String] = [
        "as", "async", "await", "break", "const", "continue", "crate", "else", "enum",
        "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop", "match",
        "mod", "move", "mut", "Option", "pub", "ref", "Result", "return", "self", "Self",
        "static", "String", "struct", "super", "trait", "true", "type", "unsafe", "use",
        "Vec", "where", "while",
    ]

    private static let rustSnippets: [(label: String, insertText: String, detail: String)] = [
        ("fn", "fn name() {\n    \n}", "Rust function"),
        ("match", "match value {\n    _ => todo!(),\n}", "Rust match arm"),
    ]
}
