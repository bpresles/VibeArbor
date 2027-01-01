import Darwin
import Foundation
import VibeArborContracts

/// Errors raised by `OmpConfigurationStore` and `WorkspaceAgentsDocStore`.
public enum OmpConfigError: Error, LocalizedError, Sendable, Equatable {
    case invalidPath(String)
    case pathEscapesSandbox(String)
    case symlinkRejected(String)
    case invalidSlug(String)
    case reservedAgentName(String)
    case missingRequiredField(String)
    case invalidFieldValue(field: String, value: String)
    case invalidCompactionThreshold(String)
    case yamlParseError(String)
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidPath(detail):
            return "Invalid configuration path: \(detail)"
        case let .pathEscapesSandbox(path):
            return "Configuration path escapes sandbox root: \(path)"
        case let .symlinkRejected(path):
            return "Symbolic link is not permitted at path: \(path)"
        case let .invalidSlug(slug):
            return "Invalid identifier '\(slug)'. Expected lowercase alphanumeric slug matching ^[a-z0-9][a-z0-9_-]{0,63}$."
        case let .reservedAgentName(name):
            return "Agent name '\(name)' is reserved by oh-my-pi and cannot be used."
        case let .missingRequiredField(field):
            return "Missing required field: \(field)"
        case let .invalidFieldValue(field, value):
            return "Invalid value '\(value)' for field '\(field)'."
        case let .invalidCompactionThreshold(value):
            return "Invalid compaction threshold '\(value)'. Expected positive integer, 'f<int>', or percentage in (0, 100]."
        case let .yamlParseError(detail):
            return "Failed to parse YAML: \(detail)"
        case let .ioFailure(detail):
            return "Configuration I/O error: \(detail)"
        }
    }
}

// MARK: - Pure-Swift YAML Codec Subset

internal enum OmpYAMLNode: Equatable, Sendable {
    case mapping([(key: String, value: OmpYAMLNode)])
    case array([OmpYAMLNode])
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case null

    static func == (lhs: OmpYAMLNode, rhs: OmpYAMLNode) -> Bool {
        switch (lhs, rhs) {
        case let (.mapping(l), .mapping(r)):
            guard l.count == r.count else { return false }
            return zip(l, r).allSatisfy { $0.key == $1.key && $0.value == $1.value }
        case let (.array(l), .array(r)):
            return l == r
        case let (.string(l), .string(r)):
            return l == r
        case let (.int(l), .int(r)):
            return l == r
        case let (.double(l), .double(r)):
            return l == r
        case let (.bool(l), .bool(r)):
            return l == r
        case (.null, .null):
            return true
        default:
            return false
        }
    }

    var mappingEntries: [(key: String, value: OmpYAMLNode)]? {
        if case let .mapping(entries) = self { return entries }
        return nil
    }

    var arrayValues: [OmpYAMLNode]? {
        if case let .array(values) = self { return values }
        return nil
    }

    var stringValue: String? {
        switch self {
        case let .string(s):
            return s
        case let .int(i):
            return String(i)
        case let .double(d):
            return String(d)
        case let .bool(b):
            return b ? "true" : "false"
        default:
            return nil
        }
    }

    var intValue: Int? {
        switch self {
        case let .int(i):
            return i
        case let .double(d) where d.isFinite && Double(Int(d)) == d:
            return Int(d)
        case let .string(s):
            return Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case let .double(d):
            return d
        case let .int(i):
            return Double(i)
        case let .string(s):
            return Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    var boolValue: Bool? {
        switch self {
        case let .bool(b):
            return b
        case let .string(s):
            switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true": return true
            case "false": return false
            default: return nil
            }
        default:
            return nil
        }
    }

    func value(forKey key: String) -> OmpYAMLNode? {
        mappingEntries?.first(where: { $0.key == key })?.value
    }

    mutating func setValue(_ newValue: OmpYAMLNode?, forKey key: String) {
        var entries = mappingEntries ?? []
        if let idx = entries.firstIndex(where: { $0.key == key }) {
            if let newValue {
                entries[idx] = (key: key, value: newValue)
            } else {
                entries.remove(at: idx)
            }
        } else if let newValue {
            entries.append((key: key, value: newValue))
        }
        self = .mapping(entries)
    }
}

internal enum OmpYAMLCodec {
    struct TopLevelSection: Equatable {
        let key: String
        let rawBlock: String
    }

    struct TopLevelDocument {
        var leadingLines: [String]
        var sections: [TopLevelSection]
    }

    // MARK: - Top-Level Section Splitting (Preserves Unknown Sections Verbatim)

    static func splitTopLevelDocument(_ text: String) -> TopLevelDocument {
        let normalized = normalizeNewlines(text)
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var leading: [String] = []
        var sections: [TopLevelSection] = []

        var currentKey: String?
        var currentLines: [String] = []

        for (index, line) in lines.enumerated() {
            if index == lines.count - 1 && line.isEmpty && currentKey == nil && leading.isEmpty {
                continue
            }

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let indent = leadingSpacesCount(line)

            if currentKey == nil && (trimmed == "---" || trimmed == "...") {
                leading.append(line)
                continue
            }

            if indent == 0,
               !trimmed.isEmpty,
               !trimmed.hasPrefix("#"),
               !trimmed.hasPrefix("- "),
               trimmed != "-",
               trimmed != "---",
               trimmed != "...",
               let split = splitKeyValue(trimmed)
            {
                if let key = currentKey {
                    let block = trimTrailingEmptyLines(currentLines).joined(separator: "\n")
                    sections.append(TopLevelSection(key: key, rawBlock: block))
                }
                currentKey = split.key
                currentLines = [line]
            } else if currentKey != nil {
                currentLines.append(line)
            } else {
                leading.append(line)
            }
        }

        if let key = currentKey {
            let block = trimTrailingEmptyLines(currentLines).joined(separator: "\n")
            sections.append(TopLevelSection(key: key, rawBlock: block))
        }

        return TopLevelDocument(
            leadingLines: trimTrailingEmptyLines(leading),
            sections: sections
        )
    }

    private static func trimTrailingEmptyLines(_ lines: [String]) -> [String] {
        var copy = lines
        while let last = copy.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            copy.removeLast()
        }
        return copy
    }

    // MARK: - Frontmatter Parsing & Serialization

    static func parseFrontmatterDocument(_ text: String) throws -> (frontmatter: OmpYAMLNode, body: String) {
        let normalized = normalizeNewlines(text)
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        guard let firstLine = lines.first,
              firstLine.trimmingCharacters(in: .whitespaces) == "---"
        else {
            return (.mapping([]), normalized)
        }

        var closingIndex: Int?
        for idx in 1..<lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." {
                closingIndex = idx
                break
            }
        }

        guard let endIdx = closingIndex else {
            throw OmpConfigError.yamlParseError("Unterminated YAML frontmatter block.")
        }

        let yamlText = lines[1..<endIdx].joined(separator: "\n")
        let parsedFrontmatter = try parse(yamlText)

        let bodyLines: ArraySlice<String>
        let nextIdx = endIdx + 1
        if nextIdx < lines.count && lines[nextIdx].isEmpty {
            bodyLines = lines[(nextIdx + 1)...]
        } else if nextIdx < lines.count {
            bodyLines = lines[nextIdx...]
        } else {
            bodyLines = []
        }

        return (parsedFrontmatter, bodyLines.joined(separator: "\n"))
    }

    static func serializeFrontmatterDocument(
        entries: [(key: String, value: OmpYAMLNode)],
        body: String
    ) -> String {
        var out = "---\n"
        if !entries.isEmpty {
            out += serialize(.mapping(entries))
            if !out.hasSuffix("\n") {
                out += "\n"
            }
        }
        out += "---\n"
        let cleanBody = normalizeNewlines(body)
        if !cleanBody.isEmpty {
            out += "\n"
            out += cleanBody
            if !out.hasSuffix("\n") {
                out += "\n"
            }
        }
        return out
    }

    // MARK: - YAML Parser

    static func parse(_ text: String) throws -> OmpYAMLNode {
        let normalized = normalizeNewlines(text)
        let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var cursor = 0
        advancePastIgnorableLines(rawLines: rawLines, cursor: &cursor)
        guard cursor < rawLines.count else {
            return .mapping([])
        }
        return try parseBlock(rawLines: rawLines, cursor: &cursor, minIndent: 0)
    }

    private static func advancePastIgnorableLines(rawLines: [String], cursor: inout Int) {
        while cursor < rawLines.count {
            let stripped = stripInlineComment(rawLines[cursor])
            let trimmed = stripped.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "---" || trimmed == "..." {
                cursor += 1
            } else {
                break
            }
        }
    }

    private static func parseBlock(
        rawLines: [String],
        cursor: inout Int,
        minIndent: Int
    ) throws -> OmpYAMLNode {
        advancePastIgnorableLines(rawLines: rawLines, cursor: &cursor)
        guard cursor < rawLines.count else { return .null }

        let firstStripped = stripInlineComment(rawLines[cursor])
        let firstTrimmed = firstStripped.trimmingCharacters(in: .whitespaces)
        let baseIndent = leadingSpacesCount(firstStripped)
        guard baseIndent >= minIndent else { return .null }

        if isSequenceLine(firstTrimmed) {
            var items: [OmpYAMLNode] = []
            while cursor < rawLines.count {
                advancePastIgnorableLines(rawLines: rawLines, cursor: &cursor)
                guard cursor < rawLines.count else { break }

                let stripped = stripInlineComment(rawLines[cursor])
                let trimmed = stripped.trimmingCharacters(in: .whitespaces)
                let indent = leadingSpacesCount(stripped)

                if indent < baseIndent { break }
                if indent > baseIndent {
                    throw OmpConfigError.yamlParseError("Unexpected indentation near '\(trimmed)'.")
                }
                guard isSequenceLine(trimmed) else { break }

                let afterDash = String(trimmed.dropFirst(1)).trimmingCharacters(in: .whitespaces)
                cursor += 1

                if afterDash.isEmpty {
                    advancePastIgnorableLines(rawLines: rawLines, cursor: &cursor)
                    if cursor < rawLines.count && leadingSpacesCount(rawLines[cursor]) > baseIndent {
                        let nested = try parseBlock(rawLines: rawLines, cursor: &cursor, minIndent: baseIndent + 1)
                        items.append(nested)
                    } else {
                        items.append(.null)
                    }
                } else if let split = splitKeyValue(afterDash) {
                    var entries: [(key: String, value: OmpYAMLNode)] = []
                    let firstVal: OmpYAMLNode
                    if let inline = split.rawValue {
                        if inline == "|" || inline == "|-" || inline == ">" || inline == ">-" {
                            let blockText = collectBlockScalar(
                                rawLines: rawLines,
                                cursor: &cursor,
                                parentIndent: baseIndent + 1,
                                folded: inline.hasPrefix(">")
                            )
                            firstVal = .string(blockText)
                        } else {
                            firstVal = try parseScalarOrInline(inline)
                        }
                    } else {
                        advancePastIgnorableLines(rawLines: rawLines, cursor: &cursor)
                        if cursor < rawLines.count && leadingSpacesCount(rawLines[cursor]) > baseIndent + 1 {
                            firstVal = try parseBlock(rawLines: rawLines, cursor: &cursor, minIndent: baseIndent + 2)
                        } else {
                            firstVal = .null
                        }
                    }
                    entries.append((key: split.key, value: firstVal))

                    advancePastIgnorableLines(rawLines: rawLines, cursor: &cursor)
                    if cursor < rawLines.count {
                        let nextStripped = stripInlineComment(rawLines[cursor])
                        let nextTrimmed = nextStripped.trimmingCharacters(in: .whitespaces)
                        if leadingSpacesCount(nextStripped) > baseIndent && !isSequenceLine(nextTrimmed) {
                            let rest = try parseBlock(rawLines: rawLines, cursor: &cursor, minIndent: baseIndent + 1)
                            if let restEntries = rest.mappingEntries {
                                entries.append(contentsOf: restEntries)
                            }
                        }
                    }
                    items.append(.mapping(entries))
                } else {
                    items.append(try parseScalarOrInline(afterDash))
                }
            }
            return .array(items)
        }

        // Mapping block
        var entries: [(key: String, value: OmpYAMLNode)] = []
        while cursor < rawLines.count {
            advancePastIgnorableLines(rawLines: rawLines, cursor: &cursor)
            guard cursor < rawLines.count else { break }

            let stripped = stripInlineComment(rawLines[cursor])
            let trimmed = stripped.trimmingCharacters(in: .whitespaces)
            let indent = leadingSpacesCount(stripped)

            if indent < baseIndent { break }
            if indent > baseIndent {
                throw OmpConfigError.yamlParseError("Unexpected indentation near '\(trimmed)'.")
            }
            if isSequenceLine(trimmed) {
                break
            }
            guard let split = splitKeyValue(trimmed) else {
                throw OmpConfigError.yamlParseError("Expected 'key: value' near '\(trimmed)'.")
            }
            cursor += 1

            let value: OmpYAMLNode
            if let rawVal = split.rawValue {
                if rawVal == "|" || rawVal == "|-" || rawVal == ">" || rawVal == ">-" {
                    let blockText = collectBlockScalar(
                        rawLines: rawLines,
                        cursor: &cursor,
                        parentIndent: baseIndent,
                        folded: rawVal.hasPrefix(">")
                    )
                    value = .string(blockText)
                } else {
                    value = try parseScalarOrInline(rawVal)
                }
            } else {
                advancePastIgnorableLines(rawLines: rawLines, cursor: &cursor)
                if cursor < rawLines.count {
                    let nextStripped = stripInlineComment(rawLines[cursor])
                    let nextTrimmed = nextStripped.trimmingCharacters(in: .whitespaces)
                    let nextIndent = leadingSpacesCount(nextStripped)
                    if nextIndent > baseIndent {
                        value = try parseBlock(rawLines: rawLines, cursor: &cursor, minIndent: baseIndent + 1)
                    } else if nextIndent == baseIndent && isSequenceLine(nextTrimmed) {
                        value = try parseBlock(rawLines: rawLines, cursor: &cursor, minIndent: baseIndent)
                    } else {
                        value = .null
                    }
                } else {
                    value = .null
                }
            }

            if let existingIdx = entries.firstIndex(where: { $0.key == split.key }) {
                entries[existingIdx] = (key: split.key, value: value)
            } else {
                entries.append((key: split.key, value: value))
            }
        }
        return .mapping(entries)
    }

    private static func collectBlockScalar(
        rawLines: [String],
        cursor: inout Int,
        parentIndent: Int,
        folded: Bool
    ) -> String {
        var blockLines: [(raw: String, isBlank: Bool)] = []
        while cursor < rawLines.count {
            let raw = rawLines[cursor]
            if raw.trimmingCharacters(in: .whitespaces).isEmpty {
                blockLines.append((raw: "", isBlank: true))
                cursor += 1
                continue
            }
            if leadingSpacesCount(raw) <= parentIndent {
                break
            }
            blockLines.append((raw: raw, isBlank: false))
            cursor += 1
        }

        while let last = blockLines.last, last.isBlank {
            blockLines.removeLast()
        }
        guard let firstNonBlank = blockLines.first(where: { !$0.isBlank }) else {
            return ""
        }

        let blockIndent = leadingSpacesCount(firstNonBlank.raw)
        let unindented = blockLines.map { item -> String in
            item.isBlank ? "" : dropLeadingIndent(item.raw, columns: blockIndent)
        }

        if !folded {
            return unindented.joined(separator: "\n")
        }

        var paragraphs: [String] = []
        var currentParagraph: [String] = []
        for line in unindented {
            if line.isEmpty {
                if !currentParagraph.isEmpty {
                    paragraphs.append(currentParagraph.joined(separator: " "))
                    currentParagraph.removeAll()
                }
                paragraphs.append("")
            } else {
                currentParagraph.append(line)
            }
        }
        if !currentParagraph.isEmpty {
            paragraphs.append(currentParagraph.joined(separator: " "))
        }
        return paragraphs.joined(separator: "\n")
    }

    private static func dropLeadingIndent(_ line: String, columns: Int) -> String {
        var remaining = columns
        var idx = line.startIndex
        while idx < line.endIndex && remaining > 0 {
            let ch = line[idx]
            if ch == " " {
                remaining -= 1
            } else if ch == "\t" {
                remaining -= 2
            } else {
                break
            }
            idx = line.index(after: idx)
        }
        return String(line[idx...])
    }

    private static func isSequenceLine(_ trimmed: String) -> Bool {
        trimmed == "-" || trimmed.hasPrefix("- ")
    }

    private static func splitKeyValue(_ trimmed: String) -> (key: String, rawValue: String?)? {
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("\"") || trimmed.hasPrefix("'") {
            let quote = trimmed.first!
            guard let (key, afterQuoteIdx) = parseQuotedPrefix(trimmed, quote: quote) else {
                return nil
            }
            let rest = trimmed[afterQuoteIdx...].trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix(":") else { return nil }
            let afterColon = rest.dropFirst().trimmingCharacters(in: .whitespaces)
            return (key: key, rawValue: afterColon.isEmpty ? nil : String(afterColon))
        }

        // Unquoted key: split on ':' followed by whitespace or end-of-line so model IDs like 'llama3:8b' work.
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex {
            if trimmed[idx] == ":" {
                let next = trimmed.index(after: idx)
                if next == trimmed.endIndex {
                    let key = String(trimmed[..<idx]).trimmingCharacters(in: .whitespaces)
                    return key.isEmpty ? nil : (key: key, rawValue: nil)
                }
                if trimmed[next] == " " || trimmed[next] == "\t" {
                    let key = String(trimmed[..<idx]).trimmingCharacters(in: .whitespaces)
                    let rawVal = String(trimmed[next...]).trimmingCharacters(in: .whitespaces)
                    return key.isEmpty ? nil : (key: key, rawValue: rawVal.isEmpty ? nil : rawVal)
                }
            }
            idx = trimmed.index(after: idx)
        }
        return nil
    }

    private static func parseQuotedPrefix(_ text: String, quote: Character) -> (String, String.Index)? {
        var idx = text.index(after: text.startIndex)
        var result = ""
        while idx < text.endIndex {
            let ch = text[idx]
            if quote == "\"" {
                if ch == "\\" {
                    let next = text.index(after: idx)
                    guard next < text.endIndex else { return nil }
                    let esc = text[next]
                    switch esc {
                    case "\"": result.append("\"")
                    case "\\": result.append("\\")
                    case "n": result.append("\n")
                    case "r": result.append("\r")
                    case "t": result.append("\t")
                    case "/": result.append("/")
                    case "u":
                        var hex = ""
                        var scan = text.index(after: next)
                        for _ in 0..<4 {
                            guard scan < text.endIndex else { return nil }
                            hex.append(text[scan])
                            scan = text.index(after: scan)
                        }
                        guard let codePoint = UInt32(hex, radix: 16),
                              let scalar = UnicodeScalar(codePoint)
                        else {
                            return nil
                        }
                        result.unicodeScalars.append(scalar)
                        idx = scan
                        continue
                    default: result.append(esc)
                    }
                    idx = text.index(after: next)
                    continue
                }
                if ch == "\"" {
                    return (result, text.index(after: idx))
                }
                result.append(ch)
                idx = text.index(after: idx)
            } else {
                if ch == "'" {
                    let next = text.index(after: idx)
                    if next < text.endIndex && text[next] == "'" {
                        result.append("'")
                        idx = text.index(after: next)
                        continue
                    }
                    return (result, next)
                }
                result.append(ch)
                idx = text.index(after: idx)
            }
        }
        return nil
    }

    private static func parseScalarOrInline(_ raw: String) throws -> OmpYAMLNode {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return .null }

        if trimmed.hasPrefix("\"") {
            guard let (str, endIdx) = parseQuotedPrefix(trimmed, quote: "\""),
                  trimmed[endIdx...].trimmingCharacters(in: .whitespaces).isEmpty
            else {
                throw OmpConfigError.yamlParseError("Invalid double-quoted string: \(trimmed)")
            }
            return .string(str)
        }

        if trimmed.hasPrefix("'") {
            guard let (str, endIdx) = parseQuotedPrefix(trimmed, quote: "'"),
                  trimmed[endIdx...].trimmingCharacters(in: .whitespaces).isEmpty
            else {
                throw OmpConfigError.yamlParseError("Invalid single-quoted string: \(trimmed)")
            }
            return .string(str)
        }

        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            return try parseInlineArray(trimmed)
        }

        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") {
            return try parseInlineMapping(trimmed)
        }

        switch trimmed.lowercased() {
        case "null", "~":
            return .null
        case "true":
            return .bool(true)
        case "false":
            return .bool(false)
        default:
            break
        }

        if isIntegerLiteral(trimmed), let intVal = Int(trimmed) {
            return .int(intVal)
        }
        if isDoubleLiteral(trimmed), let doubleVal = Double(trimmed), doubleVal.isFinite {
            return .double(doubleVal)
        }

        return .string(trimmed)
    }

    private static func parseInlineArray(_ text: String) throws -> OmpYAMLNode {
        let inner = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        if inner.isEmpty { return .array([]) }
        let items = try splitTopLevelCommas(inner)
        return .array(try items.map { try parseScalarOrInline($0) })
    }

    private static func parseInlineMapping(_ text: String) throws -> OmpYAMLNode {
        let inner = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        if inner.isEmpty { return .mapping([]) }
        let parts = try splitTopLevelCommas(inner)
        var entries: [(key: String, value: OmpYAMLNode)] = []
        for part in parts {
            guard let split = splitKeyValue(part.trimmingCharacters(in: .whitespaces)) else {
                throw OmpConfigError.yamlParseError("Invalid inline mapping entry: \(part)")
            }
            let val = try split.rawValue.map { try parseScalarOrInline($0) } ?? .null
            entries.append((key: split.key, value: val))
        }
        return .mapping(entries)
    }

    static func splitTopLevelCommas(_ text: String) throws -> [String] {
        var result: [String] = []
        var current = ""
        var inDoubleQuote = false
        var inSingleQuote = false
        var bracketDepth = 0
        var braceDepth = 0
        var idx = text.startIndex

        while idx < text.endIndex {
            let ch = text[idx]
            if inDoubleQuote {
                current.append(ch)
                if ch == "\\" {
                    let next = text.index(after: idx)
                    if next < text.endIndex {
                        current.append(text[next])
                        idx = text.index(after: next)
                        continue
                    }
                } else if ch == "\"" {
                    inDoubleQuote = false
                }
            } else if inSingleQuote {
                current.append(ch)
                if ch == "'" {
                    let next = text.index(after: idx)
                    if next < text.endIndex && text[next] == "'" {
                        current.append("'")
                        idx = text.index(after: next)
                        continue
                    }
                    inSingleQuote = false
                }
            } else {
                switch ch {
                case "\"":
                    inDoubleQuote = true
                    current.append(ch)
                case "'":
                    inSingleQuote = true
                    current.append(ch)
                case "[":
                    bracketDepth += 1
                    current.append(ch)
                case "]":
                    bracketDepth = max(0, bracketDepth - 1)
                    current.append(ch)
                case "{":
                    braceDepth += 1
                    current.append(ch)
                case "}":
                    braceDepth = max(0, braceDepth - 1)
                    current.append(ch)
                case "," where bracketDepth == 0 && braceDepth == 0:
                    result.append(current.trimmingCharacters(in: .whitespaces))
                    current = ""
                default:
                    current.append(ch)
                }
            }
            idx = text.index(after: idx)
        }

        if inDoubleQuote || inSingleQuote {
            throw OmpConfigError.yamlParseError("Unterminated quote inside inline collection: \(text)")
        }

        let tail = current.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty {
            result.append(tail)
        }
        return result
    }

    private static func stripInlineComment(_ line: String) -> String {
        var inDouble = false
        var inSingle = false
        var idx = line.startIndex
        var prevWasSpace = true

        while idx < line.endIndex {
            let ch = line[idx]
            if inDouble {
                if ch == "\\" {
                    let next = line.index(after: idx)
                    if next < line.endIndex {
                        idx = line.index(after: next)
                        prevWasSpace = false
                        continue
                    }
                } else if ch == "\"" {
                    inDouble = false
                }
                prevWasSpace = false
            } else if inSingle {
                if ch == "'" {
                    let next = line.index(after: idx)
                    if next < line.endIndex && line[next] == "'" {
                        idx = line.index(after: next)
                        prevWasSpace = false
                        continue
                    }
                    inSingle = false
                }
                prevWasSpace = false
            } else {
                if ch == "\"" {
                    inDouble = true
                    prevWasSpace = false
                } else if ch == "'" {
                    inSingle = true
                    prevWasSpace = false
                } else if ch == "#" && prevWasSpace {
                    return String(line[..<idx])
                } else {
                    prevWasSpace = (ch == " " || ch == "\t")
                }
            }
            idx = line.index(after: idx)
        }
        return line
    }

    private static func leadingSpacesCount(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " {
                count += 1
            } else if ch == "\t" {
                count += 2
            } else {
                break
            }
        }
        return count
    }

    private static func normalizeNewlines(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func isIntegerLiteral(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        let digits = s.hasPrefix("-") ? String(s.dropFirst()) : s
        guard !digits.isEmpty else { return false }
        return digits.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }

    private static func isDoubleLiteral(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        let body = s.hasPrefix("-") ? String(s.dropFirst()) : s
        guard !body.isEmpty, body.contains(".") || body.contains("e") || body.contains("E") else {
            return false
        }
        let allowed = CharacterSet(charactersIn: "0123456789.eE+-")
        return body.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    // MARK: - YAML Serializer

    static func serialize(_ node: OmpYAMLNode, indent: Int = 0) -> String {
        let prefix = String(repeating: "  ", count: indent)
        switch node {
        case let .mapping(entries):
            if entries.isEmpty {
                return "\(prefix){}\n"
            }
            var lines: [String] = []
            for (key, value) in entries {
                let encodedKey = encodeKey(key)
                switch value {
                case let .mapping(subEntries):
                    if subEntries.isEmpty {
                        lines.append("\(prefix)\(encodedKey): {}")
                    } else {
                        lines.append("\(prefix)\(encodedKey):")
                        lines.append(trimTrailingNewline(serialize(value, indent: indent + 1)))
                    }
                case let .array(items):
                    if items.isEmpty {
                        lines.append("\(prefix)\(encodedKey): []")
                    } else {
                        lines.append("\(prefix)\(encodedKey):")
                        lines.append(trimTrailingNewline(serialize(value, indent: indent + 1)))
                    }
                default:
                    lines.append("\(prefix)\(encodedKey): \(encodeScalar(value))")
                }
            }
            return lines.joined(separator: "\n") + "\n"

        case let .array(items):
            if items.isEmpty {
                return "\(prefix)[]\n"
            }
            var lines: [String] = []
            for item in items {
                switch item {
                case let .mapping(subEntries) where !subEntries.isEmpty:
                    let first = subEntries[0]
                    lines.append("\(prefix)- \(encodeKey(first.key)): \(encodeInlineOrScalar(first.value))")
                    if subEntries.count > 1 {
                        let tail = Array(subEntries.dropFirst())
                        lines.append(trimTrailingNewline(serialize(.mapping(tail), indent: indent + 1)))
                    }
                case let .array(subItems) where !subItems.isEmpty:
                    lines.append("\(prefix)-")
                    lines.append(trimTrailingNewline(serialize(.array(subItems), indent: indent + 1)))
                default:
                    lines.append("\(prefix)- \(encodeScalar(item))")
                }
            }
            return lines.joined(separator: "\n") + "\n"

        default:
            return "\(prefix)\(encodeScalar(node))\n"
        }
    }

    private static func encodeInlineOrScalar(_ node: OmpYAMLNode) -> String {
        switch node {
        case let .array(items):
            return "[\(items.map(encodeScalar).joined(separator: ", "))]"
        case let .mapping(entries):
            let pairs = entries.map { "\(encodeKey($0.key)): \(encodeInlineOrScalar($0.value))" }
            return "{\(pairs.joined(separator: ", "))}"
        default:
            return encodeScalar(node)
        }
    }

    private static func encodeKey(_ key: String) -> String {
        if needsQuoting(key, isKey: true) {
            return doubleQuoted(key)
        }
        return key
    }

    private static func encodeScalar(_ node: OmpYAMLNode) -> String {
        switch node {
        case .null:
            return "null"
        case let .bool(b):
            return b ? "true" : "false"
        case let .int(i):
            return String(i)
        case let .double(d):
            if d.isFinite {
                if Double(Int64(exactly: d) ?? 0) == d && d.rounded() == d && abs(d) < 1e15 {
                    return String(format: "%.1f", d)
                }
                return String(d)
            }
            return "null"
        case let .string(s):
            return needsQuoting(s, isKey: false) ? doubleQuoted(s) : s
        case let .array(items):
            return "[\(items.map(encodeScalar).joined(separator: ", "))]"
        case let .mapping(entries):
            let pairs = entries.map { "\(encodeKey($0.key)): \(encodeInlineOrScalar($0.value))" }
            return "{\(pairs.joined(separator: ", "))}"
        }
    }

    private static func needsQuoting(_ s: String, isKey: Bool) -> Bool {
        if s.isEmpty { return true }
        if s.first?.isWhitespace == true || s.last?.isWhitespace == true { return true }

        let lower = s.lowercased()
        let reservedKeywords: Set<String> = [
            "true", "false", "yes", "no", "on", "off", "y", "n",
            "null", "~", ".nan", ".inf", "-.inf", "+.inf",
        ]
        if reservedKeywords.contains(lower) {
            return true
        }
        if isIntegerLiteral(s) || isDoubleLiteral(s) {
            return true
        }

        if let first = s.first, "-?:,#&*!|>'\"%@`[{".contains(first) {
            return true
        }

        for scalar in s.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return true
            }
        }

        let specialChars = CharacterSet(charactersIn: ":#\"'\\[]{},")
        if s.rangeOfCharacter(from: specialChars) != nil {
            return true
        }

        if isKey && s.contains(" ") {
            return true
        }
        return false
    }

    private static func doubleQuoted(_ s: String) -> String {
        var escaped = "\""
        for scalar in s.unicodeScalars {
            switch scalar.value {
            case 0x5C: escaped += "\\\\"
            case 0x22: escaped += "\\\""
            case 0x0A: escaped += "\\n"
            case 0x0D: escaped += "\\r"
            case 0x09: escaped += "\\t"
            case 0x00..<0x20, 0x7F:
                escaped += String(format: "\\u%04X", scalar.value)
            default:
                escaped.unicodeScalars.append(scalar)
            }
        }
        escaped += "\""
        return escaped
    }

    private static func trimTrailingNewline(_ s: String) -> String {
        s.hasSuffix("\n") ? String(s.dropLast()) : s
    }
}

// MARK: - OmpConfigurationStore

/// Atomic, sandbox-confined persistence manager for `oh-my-pi` configuration under `<ompConfigRoot>/agent/`.
public final class OmpConfigurationStore: @unchecked Sendable {
    public static let reservedAgentNames: Set<String> = ["main", "sub"]
    private static let slugRegex = try! NSRegularExpression(pattern: "^[a-z0-9][a-z0-9_-]{0,63}$")

    private let lock = NSLock()
    public let ompConfigRoot: URL
    public let agentDirectory: URL

    public init(
        ompConfigRoot: URL? = nil,
        appGroupContainer: AppGroupContainer = AppGroupContainer()
    ) {
        let rawRoot = ompConfigRoot
            ?? appGroupContainer.layoutURLs().internalRoot.appendingPathComponent("omp", isDirectory: true)
        let canonicalRoot = ACPPermissionPolicy.canonicalizePath(rawRoot.path, relativeTo: nil)
            ?? rawRoot.standardizedFileURL
        self.ompConfigRoot = canonicalRoot
        self.agentDirectory = canonicalRoot.appendingPathComponent("agent", isDirectory: true)
    }

    // MARK: - Built-in & Starter Templates

    /// Four clonable built-in agent templates ready for 1-tap cloning in VibeArbor.
    public static let builtInAgentTemplates: [OmpCustomAgentSpec] = [
        OmpCustomAgentSpec(
            slug: "software-architect",
            name: "software-architect",
            description: "Analyze requirements, design module boundaries, and produce implementation plans before coding.",
            models: ["@plan", "@slow"],
            thinkingLevel: .high,
            tools: ["read", "grep", "find", "git"],
            spawnsMode: .none,
            memoryEnabled: true,
            softRequestBudget: nil,
            isDisabled: false,
            systemPrompt: """
            You are a principal software architect. Inspect the repository thoroughly before proposing changes.
            Focus on clean module boundaries, security invariants, edge cases, and testable contracts.
            Do not modify files directly; return a concise, actionable architectural specification with exact file and symbol references.
            """
        ),
        OmpCustomAgentSpec(
            slug: "senior-dev",
            name: "senior-dev",
            description: "Implement features, refactors, and comprehensive automated tests with strict adherence to project conventions.",
            models: ["@default", "@task"],
            thinkingLevel: .medium,
            tools: ["read", "write", "edit", "grep", "find", "bash", "git"],
            spawnsMode: .none,
            memoryEnabled: true,
            softRequestBudget: nil,
            isDisabled: false,
            systemPrompt: """
            You are a senior polyglot engineer. Read existing code and tests before editing, follow repository conventions,
            and deliver clean, production-grade implementations paired with thorough automated tests.
            Run the project's test suite and report only observed results.
            """
        ),
        OmpCustomAgentSpec(
            slug: "code-reviewer",
            name: "code-reviewer",
            description: "Audit diffs and changed files for bugs, security issues, concurrency hazards, and missing tests.",
            models: ["@slow", "@default"],
            thinkingLevel: .high,
            tools: ["read", "grep", "find", "git"],
            spawnsMode: .none,
            memoryEnabled: false,
            softRequestBudget: nil,
            isDisabled: false,
            systemPrompt: """
            You are a rigorous code reviewer. Inspect diffs, call sites, and tests.
            Report concrete findings ordered by severity with exact file paths, line numbers, and actionable fixes.
            Do not edit files.
            """
        ),
        OmpCustomAgentSpec(
            slug: "scout",
            name: "scout",
            description: "Fast codebase exploration specialist for locating symbols, files, and call paths.",
            models: ["@smol", "@tiny"],
            thinkingLevel: .low,
            tools: ["read", "grep", "find"],
            spawnsMode: .none,
            memoryEnabled: false,
            softRequestBudget: nil,
            isDisabled: false,
            systemPrompt: """
            You are a fast codebase scout. Locate relevant files, symbols, and configuration entries quickly.
            Return compact summaries with exact file paths and line ranges without modifying anything.
            """
        ),
    ]

    public static let starterSkillTemplates: [OmpSkillDocument] = [
        OmpSkillDocument(
            slug: "web-ui-accessibility",
            name: "Web UI & Accessibility",
            description: "Guidelines for responsive web layouts, semantic HTML, keyboard accessibility (ARIA/WCAG), and Core Web Vitals.",
            enabled: true,
            body: """
            # Web UI & Accessibility

            - Use semantic HTML landmarks (`main`, `nav`, `header`, `button`, `label`) and preserve logical heading order and focus rings.
            - Build responsive layouts with modern CSS (`flex`, `grid`, container queries) and avoid layout shifts (CLS) with explicit media dimensions.
            - Ensure interactive controls are keyboard-operable (`Tab`, `Enter`, `Space`, `Escape`), meet WCAG AA contrast, and respect `prefers-reduced-motion`.
            """
        ),
        OmpSkillDocument(
            slug: "typescript-strict-tests",
            name: "TypeScript Strict Tests",
            description: "Standards for strict TypeScript typing, avoiding unsafe any casts, and writing deterministic unit tests.",
            enabled: true,
            body: """
            # TypeScript Strict Tests

            - Avoid `any` and unchecked `as` casts; validate untrusted payloads with explicit type guards or schemas.
            - Keep tests deterministic: fake timers, inject clocks/transports, and assert both happy paths and boundary failures.
            """
        ),
    ]

    public static let starterPromptTemplates: [OmpPromptTemplateDocument] = [
        OmpPromptTemplateDocument(
            slug: "review-pr",
            description: "Review staged or recent git changes for correctness, security, and test coverage.",
            body: """
            Review the current branch changes ($ARGUMENTS) for correctness, security vulnerabilities, concurrency hazards, and missing tests.
            List findings by severity with exact file paths and line references.
            """
        ),
        OmpPromptTemplateDocument(
            slug: "fix-tests",
            description: "Diagnose and fix failing automated tests in the workspace.",
            body: """
            Run the failing test target ($1), identify the root cause without weakening assertions, and fix both implementation and tests cleanly.
            """
        ),
        OmpPromptTemplateDocument(
            slug: "explain-diff",
            description: "Summarize the behavioral impact and risks of a git diff.",
            body: """
            Inspect the git diff ($ARGUMENTS) and explain:
            1. Summary of behavioral changes
            2. Public API or schema impacts
            3. Potential regressions or edge cases to verify
            """
        ),
    ]

    // MARK: - Slug & Path Validation

    public static func validateSlug(_ raw: String) throws -> String {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else {
            throw OmpConfigError.invalidSlug(raw)
        }
        let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        guard slugRegex.firstMatch(in: normalized, options: [], range: range) != nil else {
            throw OmpConfigError.invalidSlug(raw)
        }
        return normalized
    }

    public static func validateAgentSlug(_ raw: String) throws -> String {
        let slug = try validateSlug(raw)
        if reservedAgentNames.contains(slug) {
            throw OmpConfigError.reservedAgentName(raw)
        }
        return slug
    }

    @discardableResult
    public func ensureAgentDirectory() throws -> URL {
        try ensureDirectoryConfined(agentDirectory)
    }

    internal func performLocked<T>(_ body: () throws -> T) rethrows -> T {
        try lock.withLock(body)
    }

    private func ensureDirectoryConfined(_ dirURL: URL) throws -> URL {
        let canonicalRoot = ACPPermissionPolicy.canonicalizePath(ompConfigRoot.path, relativeTo: nil)
            ?? ompConfigRoot.standardizedFileURL
        try rejectSymlinkComponents(from: canonicalRoot, downTo: dirURL)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        guard let canonicalDir = ACPPermissionPolicy.canonicalizePath(dirURL.path, relativeTo: nil),
              isPath(canonicalDir, insideDirectory: canonicalRoot)
        else {
            throw OmpConfigError.pathEscapesSandbox(dirURL.path)
        }
        return canonicalDir
    }

    private func resolveConfinedFile(_ relativePath: String) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0")
        else {
            throw OmpConfigError.invalidPath(relativePath)
        }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.contains(""), !components.contains("."), !components.contains("..") else {
            throw OmpConfigError.invalidPath(relativePath)
        }

        let canonicalAgentDir = try canonicalAgentDirectoryIfExistsOrPlanned()
        try rejectSymlinkComponents(from: canonicalAgentDir, relativeComponents: components)

        guard let resolved = ACPPermissionPolicy.canonicalizePath(trimmed, relativeTo: canonicalAgentDir),
              isPath(resolved, insideDirectory: canonicalAgentDir)
        else {
            throw OmpConfigError.pathEscapesSandbox(relativePath)
        }
        return resolved
    }

    private func canonicalAgentDirectoryIfExistsOrPlanned() throws -> URL {
        let canonicalRoot = ACPPermissionPolicy.canonicalizePath(ompConfigRoot.path, relativeTo: nil)
            ?? ompConfigRoot.standardizedFileURL
        let planned = canonicalRoot.appendingPathComponent("agent", isDirectory: true)
        try rejectSymlinkComponents(from: canonicalRoot, downTo: planned)
        return ACPPermissionPolicy.canonicalizePath(planned.path, relativeTo: nil) ?? planned.standardizedFileURL
    }

    private func rejectSymlinkComponents(from root: URL, downTo target: URL) throws {
        let rootComps = normalizedComponents(for: root)
        let targetComps = normalizedComponents(for: target)
        guard targetComps.count >= rootComps.count,
              Array(targetComps.prefix(rootComps.count)) == rootComps
        else {
            throw OmpConfigError.pathEscapesSandbox(target.path)
        }
        let rel = Array(targetComps.dropFirst(rootComps.count))
        try rejectSymlinkComponents(from: root, relativeComponents: rel)
    }

    private func rejectSymlinkComponents(from base: URL, relativeComponents: [String]) throws {
        var current = base
        for component in relativeComponents {
            current = current.appendingPathComponent(component, isDirectory: false)
            var st = stat()
            if lstat(current.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
                throw OmpConfigError.symlinkRejected(current.path)
            }
        }
    }

    private func normalizedComponents(for url: URL) -> [String] {
        Self.normalizeSystemPrefix(url.standardizedFileURL.path)
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
    }

    private static func normalizeSystemPrefix(_ path: String) -> String {
        for alias in ["/private/var", "/private/tmp", "/private/etc"] {
            if path == alias || path.hasPrefix(alias + "/") {
                return String(path.dropFirst("/private".count))
            }
        }
        return path
    }

    private func isPath(_ candidate: URL, insideDirectory directory: URL) -> Bool {
        let dirPath = Self.normalizeSystemPrefix(directory.path)
        let candPath = Self.normalizeSystemPrefix(candidate.path)
        if candPath == dirPath { return true }
        let prefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        return candPath.hasPrefix(prefix)
    }

    // MARK: - Snapshot Load

    public func loadSnapshot() throws -> OmpConfigurationSnapshot {
        try lock.withLock {
            try loadSnapshotUnlocked()
        }
    }

    private func loadSnapshotUnlocked() throws -> OmpConfigurationSnapshot {
        let configDoc = try loadConfigDocumentUnlocked()
        let configNode = try parseConfigNodeUnlocked(from: configDoc)

        let roles = parseModelRoles(from: configNode)
        let enabledModels = parseStringArray(configNode.value(forKey: "enabledModels"))
        let modelProviderOrder = parseStringArray(configNode.value(forKey: "modelProviderOrder"))

        let compactionThresholds = parseCompactionThresholds(from: configNode)
        let modelOverrides = try loadModelOverridesUnlocked(compactionThresholds: compactionThresholds)

        let taskNode = configNode.value(forKey: "task")
        let agentBudgets = parseAgentBudgets(from: taskNode)
        let disabledAgents = Set(parseStringArray(taskNode?.value(forKey: "disabledAgents")).map { $0.lowercased() })

        let agents = try loadAgentsUnlocked(budgets: agentBudgets, disabledSet: disabledAgents)
        let skills = try loadSkillsUnlocked()
        let prompts = try loadPromptsUnlocked()

        let profileExt = try loadProfileExtensionUnlocked()
        let appearance = parseAppearance(from: configNode, profileExtension: profileExt)
        let approvalMode = parseApprovalMode(from: configNode)

        return OmpConfigurationSnapshot(
            modelRoles: roles,
            enabledModels: enabledModels,
            modelProviderOrder: modelProviderOrder,
            modelOverrides: modelOverrides,
            agents: agents,
            skills: skills,
            prompts: prompts,
            appearance: appearance,
            approvalRules: profileExt.approvalRules,
            approvalMode: approvalMode
        )
    }

    // MARK: - Save Operations

    public func saveModelRolesAndFilters(
        modelRoles: [OmpModelRoleAssignment],
        enabledModels: [String],
        modelProviderOrder: [String]
    ) throws {
        try lock.withLock {
            var doc = try loadConfigDocumentUnlocked()

            var roleEntries: [(key: String, value: OmpYAMLNode)] = []
            for assignment in modelRoles {
                let role = assignment.role.trimmingCharacters(in: .whitespacesAndNewlines)
                let formatted = assignment.formattedValue
                guard !role.isEmpty, !formatted.isEmpty else { continue }
                if let idx = roleEntries.firstIndex(where: { $0.key == role }) {
                    roleEntries[idx] = (key: role, value: .string(formatted))
                } else {
                    roleEntries.append((key: role, value: .string(formatted)))
                }
            }
            updateSection(
                in: &doc,
                key: "modelRoles",
                node: roleEntries.isEmpty ? nil : .mapping(roleEntries)
            )

            let cleanEnabled = enabledModels
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            updateSection(
                in: &doc,
                key: "enabledModels",
                node: cleanEnabled.isEmpty ? nil : .array(cleanEnabled.map { .string($0) })
            )

            let cleanOrder = modelProviderOrder
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            updateSection(
                in: &doc,
                key: "modelProviderOrder",
                node: cleanOrder.isEmpty ? nil : .array(cleanOrder.map { .string($0) })
            )

            try writeConfigDocumentUnlocked(doc)
        }
    }

    public func saveModelOverrides(_ overrides: [OmpModelOverride]) throws {
        try lock.withLock {
            var validated: [OmpModelOverride] = []
            validated.reserveCapacity(overrides.count)

            for item in overrides {
                let providerKey = item.providerKey.trimmingCharacters(in: .whitespacesAndNewlines)
                let modelID = item.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !providerKey.isEmpty, !providerKey.contains("/"), !providerKey.contains("..") else {
                    throw OmpConfigError.invalidFieldValue(field: "providerKey", value: item.providerKey)
                }
                guard !modelID.isEmpty else {
                    throw OmpConfigError.missingRequiredField("modelID")
                }

                var threshold: String? = item.compactionThreshold?.trimmingCharacters(in: .whitespacesAndNewlines)
                if threshold?.isEmpty == true {
                    threshold = nil
                }
                if let threshold, !OmpModelOverride.isValidCompactionThreshold(threshold) {
                    throw OmpConfigError.invalidCompactionThreshold(threshold)
                }

                var normalized = item
                normalized.providerKey = providerKey
                normalized.modelID = modelID
                normalized.compactionThreshold = threshold
                validated.append(normalized)
            }

            // 1. Write models.yml (preserving non-secret provider metadata if any, never secrets).
            var providersEntries: [(key: String, value: OmpYAMLNode)] = []
            let grouped = Dictionary(grouping: validated, by: { $0.providerKey })
            for providerKey in grouped.keys.sorted() {
                let items = grouped[providerKey] ?? []
                var overrideEntries: [(key: String, value: OmpYAMLNode)] = []
                for override in items.sorted(by: { $0.modelID < $1.modelID }) {
                    var fields: [(key: String, value: OmpYAMLNode)] = []
                    if let cw = override.contextWindow, cw > 0 {
                        fields.append(("contextWindow", .int(cw)))
                    }
                    if let mt = override.maxTokens, mt > 0 {
                        fields.append(("maxTokens", .int(mt)))
                    }
                    if let r = override.reasoning {
                        fields.append(("reasoning", .bool(r)))
                    }

                    var costFields: [(key: String, value: OmpYAMLNode)] = []
                    if let v = override.inputCostPerMillion { costFields.append(("input", .double(v))) }
                    if let v = override.outputCostPerMillion { costFields.append(("output", .double(v))) }
                    if let v = override.cacheReadCostPerMillion { costFields.append(("cacheRead", .double(v))) }
                    if let v = override.cacheWriteCostPerMillion { costFields.append(("cacheWrite", .double(v))) }
                    if !costFields.isEmpty {
                        fields.append(("cost", .mapping(costFields)))
                    }

                    if !fields.isEmpty {
                        overrideEntries.append((override.modelID, .mapping(fields)))
                    }
                }

                if !overrideEntries.isEmpty {
                    providersEntries.append((
                        providerKey,
                        .mapping([("modelOverrides", .mapping(overrideEntries))])
                    ))
                }
            }

            let modelsURL = try resolveConfinedFile("models.yml")
            if providersEntries.isEmpty {
                try removeFileIfExists(modelsURL)
            } else {
                let yaml = OmpYAMLCodec.serialize(.mapping([("providers", .mapping(providersEntries))]))
                try atomicWriteText(yaml, to: modelsURL)
            }

            // 2. Sync compaction.modelThresholds in config.yml.
            var doc = try loadConfigDocumentUnlocked()
            var compactionNode = try parseSectionNode(in: doc, key: "compaction") ?? .mapping([])
            var thresholdEntries: [(key: String, value: OmpYAMLNode)] = []
            for override in validated.sorted(by: { $0.id < $1.id }) {
                if let threshold = override.compactionThreshold {
                    thresholdEntries.append((override.id, .string(threshold)))
                }
            }
            compactionNode.setValue(
                thresholdEntries.isEmpty ? nil : .mapping(thresholdEntries),
                forKey: "modelThresholds"
            )
            let isEmptyCompaction = compactionNode.mappingEntries?.isEmpty ?? true
            updateSection(in: &doc, key: "compaction", node: isEmptyCompaction ? nil : compactionNode)
            try writeConfigDocumentUnlocked(doc)
        }
    }

    public func saveAgent(_ agent: OmpCustomAgentSpec) throws {
        try lock.withLock {
            let slug = try Self.validateAgentSlug(agent.slug)
            let cleanName = agent.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanDescription = agent.description.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanName.isEmpty else {
                throw OmpConfigError.missingRequiredField("name")
            }
            if Self.reservedAgentNames.contains(cleanName.lowercased()) {
                throw OmpConfigError.reservedAgentName(cleanName)
            }
            guard !cleanDescription.isEmpty else {
                throw OmpConfigError.missingRequiredField("description")
            }
            if let budget = agent.softRequestBudget, budget < 0 {
                throw OmpConfigError.invalidFieldValue(field: "softRequestBudget", value: String(budget))
            }

            var frontmatter: [(key: String, value: OmpYAMLNode)] = [
                ("name", .string(cleanName)),
                ("description", .string(cleanDescription)),
            ]

            let cleanModels = agent.models
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if cleanModels.count == 1 {
                frontmatter.append(("model", .string(cleanModels[0])))
            } else if cleanModels.count > 1 {
                frontmatter.append(("model", .array(cleanModels.map { .string($0) })))
            }

            if let thinkingLevel = agent.thinkingLevel {
                frontmatter.append(("thinkingLevel", .string(thinkingLevel.rawValue)))
            }

            if let tools = agent.tools {
                let cleanTools = tools
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                frontmatter.append(("tools", .array(cleanTools.map { .string($0) })))
            }

            switch agent.spawnsMode {
            case .none:
                break
            case .all:
                frontmatter.append(("spawns", .string("*")))
            case let .allowlist(allowed):
                let cleanAllowed = allowed
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if !cleanAllowed.isEmpty {
                    frontmatter.append(("spawns", .array(cleanAllowed.map { .string($0) })))
                }
            }

            if let memoryEnabled = agent.memoryEnabled {
                frontmatter.append(("memory", .bool(memoryEnabled)))
            }

            // NOTE: Do NOT write agentSoftRequestBudget or disabledAgents into frontmatter; they live in config.yml.
            let content = OmpYAMLCodec.serializeFrontmatterDocument(entries: frontmatter, body: agent.systemPrompt)
            let agentURL = try resolveConfinedFile("agents/\(slug).md")
            try atomicWriteText(content, to: agentURL)

            // Sync task.agentSoftRequestBudget & task.disabledAgents in config.yml.
            try syncAgentTaskSettingsUnlocked(
                slug: slug,
                softRequestBudget: agent.softRequestBudget,
                isDisabled: agent.isDisabled
            )
        }
    }

    public func deleteAgent(slug rawSlug: String) throws {
        try lock.withLock {
            let slug = try Self.validateAgentSlug(rawSlug)
            let agentURL = try resolveConfinedFile("agents/\(slug).md")
            try removeFileIfExists(agentURL)
            try syncAgentTaskSettingsUnlocked(slug: slug, softRequestBudget: nil, isDisabled: false)
        }
    }

    public func saveSkill(_ skill: OmpSkillDocument) throws {
        try lock.withLock {
            let slug = try Self.validateSlug(skill.slug)
            let cleanName = skill.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanDescription = skill.description.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanName.isEmpty else {
                throw OmpConfigError.missingRequiredField("name")
            }
            if cleanName.contains("/") || cleanName.contains("\\") || cleanName.contains("\0") {
                throw OmpConfigError.invalidFieldValue(field: "name", value: skill.name)
            }
            guard !cleanDescription.isEmpty else {
                throw OmpConfigError.missingRequiredField("description")
            }

            let frontmatter: [(key: String, value: OmpYAMLNode)] = [
                ("name", .string(cleanName)),
                ("description", .string(cleanDescription)),
                ("enabled", .bool(skill.enabled)),
            ]

            let content = OmpYAMLCodec.serializeFrontmatterDocument(entries: frontmatter, body: skill.body)
            let skillURL = try resolveConfinedFile("skills/\(slug)/SKILL.md")
            try atomicWriteText(content, to: skillURL)

            // Remove legacy flat skills/<slug>.md if present so there are no duplicate definitions.
            let flatURL = try resolveConfinedFile("skills/\(slug).md")
            try removeFileIfExists(flatURL)
        }
    }

    public func deleteSkill(slug rawSlug: String) throws {
        try lock.withLock {
            let slug = try Self.validateSlug(rawSlug)
            let skillFileURL = try resolveConfinedFile("skills/\(slug)/SKILL.md")
            try removeFileIfExists(skillFileURL)
            let skillDirURL = skillFileURL.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: skillDirURL.path) {
                let remaining = (try? FileManager.default.contentsOfDirectory(atPath: skillDirURL.path)) ?? []
                if remaining.isEmpty {
                    try? FileManager.default.removeItem(at: skillDirURL)
                }
            }
            let flatURL = try resolveConfinedFile("skills/\(slug).md")
            try removeFileIfExists(flatURL)
        }
    }

    public func savePrompt(_ prompt: OmpPromptTemplateDocument) throws {
        try lock.withLock {
            let slug = try Self.validateSlug(prompt.slug)
            let cleanDescription = prompt.description.trimmingCharacters(in: .whitespacesAndNewlines)
            var frontmatter: [(key: String, value: OmpYAMLNode)] = []
            if !cleanDescription.isEmpty {
                frontmatter.append(("description", .string(cleanDescription)))
            }
            let content = OmpYAMLCodec.serializeFrontmatterDocument(entries: frontmatter, body: prompt.body)
            let promptURL = try resolveConfinedFile("prompts/\(slug).md")
            try atomicWriteText(content, to: promptURL)
        }
    }

    public func deletePrompt(slug rawSlug: String) throws {
        try lock.withLock {
            let slug = try Self.validateSlug(rawSlug)
            let promptURL = try resolveConfinedFile("prompts/\(slug).md")
            try removeFileIfExists(promptURL)
        }
    }

    public func saveAppearance(_ appearance: OmpTUIAppearanceConfig) throws {
        try lock.withLock {
            var doc = try loadConfigDocumentUnlocked()

            // theme.dark / theme.light
            var themeNode = try parseSectionNode(in: doc, key: "theme") ?? .mapping([])
            let dark = appearance.darkTheme.trimmingCharacters(in: .whitespacesAndNewlines)
            let light = appearance.lightTheme.trimmingCharacters(in: .whitespacesAndNewlines)
            themeNode.setValue(.string(dark.isEmpty ? "titanium" : dark), forKey: "dark")
            themeNode.setValue(.string(light.isEmpty ? "light" : light), forKey: "light")
            updateSection(in: &doc, key: "theme", node: themeNode)

            // composer.shape (preserving any sibling composer keys)
            var composerNode = try parseSectionNode(in: doc, key: "composer") ?? .mapping([])
            composerNode.setValue(.string(appearance.composerShape.rawValue), forKey: "shape")
            updateSection(in: &doc, key: "composer", node: composerNode)

            // symbolPreset / hideThinkingBlock
            updateSection(in: &doc, key: "symbolPreset", node: .string(appearance.symbolPreset.rawValue))
            updateSection(in: &doc, key: "hideThinkingBlock", node: .bool(appearance.hideThinkingBlock))

            // session.warnCost / session.maxCost (CRITICAL: omit <= 0 or nil; clamp warn <= max when both > 0)
            let (sanitizedWarn, sanitizedMax) = Self.sanitizeSessionCostCaps(
                warn: appearance.sessionWarnCostUSD,
                max: appearance.sessionMaxCostUSD
            )
            var sessionNode = try parseSectionNode(in: doc, key: "session") ?? .mapping([])
            sessionNode.setValue(sanitizedWarn.map { .double($0) }, forKey: "warnCost")
            sessionNode.setValue(sanitizedMax.map { .double($0) }, forKey: "maxCost")
            let isEmptySession = sessionNode.mappingEntries?.isEmpty ?? true
            updateSection(in: &doc, key: "session", node: isEmptySession ? nil : sessionNode)

            try writeConfigDocumentUnlocked(doc)

            // vibearbor-profile.json (preserving approvalRules)
            var profile = try loadProfileExtensionUnlocked()
            profile.statuslinePreset = appearance.statuslinePreset
            profile.openRouterWeeklyLimitUSD = Self.positiveFiniteOrNil(appearance.openRouterWeeklyLimitUSD)
            profile.openRouterMonthlyLimitUSD = Self.positiveFiniteOrNil(appearance.openRouterMonthlyLimitUSD)
            try writeProfileExtensionUnlocked(profile)
        }
    }

    public func saveApprovalRules(_ rules: [OmpApprovalRule]) throws {
        try lock.withLock {
            var profile = try loadProfileExtensionUnlocked()
            profile.approvalRules = rules
            try writeProfileExtensionUnlocked(profile)
        }
    }

    public func loadApprovalRules() throws -> [OmpApprovalRule] {
        try lock.withLock {
            try loadProfileExtensionUnlocked().approvalRules
        }
    }

    public func loadApprovalMode() throws -> OmpApprovalMode {
        try lock.withLock {
            let doc = try loadConfigDocumentUnlocked()
            let configNode = try parseConfigNodeUnlocked(from: doc)
            return parseApprovalMode(from: configNode)
        }
    }

    public func saveApprovalMode(_ mode: OmpApprovalMode) throws {
        try lock.withLock {
            var doc = try loadConfigDocumentUnlocked()
            var toolsNode = try parseSectionNode(in: doc, key: "tools") ?? .mapping([])
            toolsNode.setValue(.string(mode.rawValue), forKey: "approvalMode")
            updateSection(in: &doc, key: "tools", node: toolsNode)
            try writeConfigDocumentUnlocked(doc)
        }
    }

    /// Reads raw UTF-8 text of configuration files under `<agentDir>` for inspection or export.
    public func loadRawConfigFiles() throws -> [String: String] {
        try lock.withLock {
            var files: [String: String] = [:]
            let root = try canonicalAgentDirectoryIfExistsOrPlanned()
            guard FileManager.default.fileExists(atPath: root.path) else {
                return files
            }

            let fixedNames = ["config.yml", "models.yml", "vibearbor-profile.json"]
            for name in fixedNames {
                let url = try resolveConfinedFile(name)
                if FileManager.default.fileExists(atPath: url.path) {
                    files[name] = try String(contentsOf: url, encoding: .utf8)
                }
            }

            for slug in try listMarkdownSlugsUnlocked(subdirectory: "agents") {
                let rel = "agents/\(slug).md"
                let url = try resolveConfinedFile(rel)
                files[rel] = try String(contentsOf: url, encoding: .utf8)
            }

            for entry in try listSkillRelativePathsUnlocked() {
                let url = try resolveConfinedFile(entry.relativePath)
                files[entry.relativePath] = try String(contentsOf: url, encoding: .utf8)
            }

            for slug in try listMarkdownSlugsUnlocked(subdirectory: "prompts") {
                let rel = "prompts/\(slug).md"
                let url = try resolveConfinedFile(rel)
                files[rel] = try String(contentsOf: url, encoding: .utf8)
            }

            return files
        }
    }

    // MARK: - JS Config Sync Payload

    /// Builds a strictly secret-free dictionary ready to dispatch as `omp.configSync`.
    public func buildJSConfigSyncPayload(
        appPreferences: AppSettingsSnapshot? = nil,
        reloadDiscovery: Bool = false
    ) -> [String: Any] {
        let snapshot = (try? loadSnapshot()) ?? OmpConfigurationSnapshot()

        var modelRolesDict: [String: String] = [:]
        for assignment in snapshot.modelRoles {
            let formatted = assignment.formattedValue
            if !assignment.role.isEmpty, !formatted.isEmpty {
                modelRolesDict[assignment.role] = formatted
            }
        }

        var overridesDict: [String: [String: [String: Any]]] = [:]
        var compactionThresholdsDict: [String: String] = [:]

        for override in snapshot.modelOverrides {
            var modelPayload: [String: Any] = [:]
            if let cw = override.contextWindow, cw > 0 {
                modelPayload["contextWindow"] = cw
            }
            if let mt = override.maxTokens, mt > 0 {
                modelPayload["maxTokens"] = mt
            }
            if let reasoning = override.reasoning {
                modelPayload["reasoning"] = reasoning
            }
            var costDict: [String: Double] = [:]
            if let v = override.inputCostPerMillion { costDict["input"] = v }
            if let v = override.outputCostPerMillion { costDict["output"] = v }
            if let v = override.cacheReadCostPerMillion { costDict["cacheRead"] = v }
            if let v = override.cacheWriteCostPerMillion { costDict["cacheWrite"] = v }
            if !costDict.isEmpty {
                modelPayload["cost"] = costDict
            }
            if !modelPayload.isEmpty {
                overridesDict[override.providerKey, default: [:]][override.modelID] = modelPayload
            }
            if let threshold = override.compactionThreshold,
               OmpModelOverride.isValidCompactionThreshold(threshold)
            {
                compactionThresholdsDict[override.id] = threshold
            }
        }

        let hideThinkingBlock: Bool
        let rawWarnCost: Double?
        let rawMaxCost: Double?
        let statuslineEnabled: Bool

        if let appPreferences {
            hideThinkingBlock = !appPreferences.ompShowThinkingBlocks
            rawWarnCost = appPreferences.ompSessionWarnCostUSD
            rawMaxCost = appPreferences.ompSessionMaxCostUSD
            statuslineEnabled = appPreferences.ompStatuslineEnabled && (snapshot.appearance.statuslinePreset != .hidden)
        } else {
            hideThinkingBlock = snapshot.appearance.hideThinkingBlock
            rawWarnCost = snapshot.appearance.sessionWarnCostUSD
            rawMaxCost = snapshot.appearance.sessionMaxCostUSD
            statuslineEnabled = snapshot.appearance.statuslinePreset != .hidden
        }

        let (warnCost, maxCost) = Self.sanitizeSessionCostCaps(warn: rawWarnCost, max: rawMaxCost)

        var softBudgetDict: [String: Int] = [:]
        var disabledAgents: [String] = []
        for agent in snapshot.agents {
            if let budget = agent.softRequestBudget, budget >= 0 {
                softBudgetDict[agent.slug] = budget
            }
            if agent.isDisabled {
                disabledAgents.append(agent.slug)
            }
        }

        let weeklyLimit = Self.positiveFiniteOrNil(snapshot.appearance.openRouterWeeklyLimitUSD)
        let monthlyLimit = Self.positiveFiniteOrNil(snapshot.appearance.openRouterMonthlyLimitUSD)

        let statuslinePayload: [String: Any] = [
            "enabled": statuslineEnabled,
            "preset": snapshot.appearance.statuslinePreset.rawValue,
            "openRouterWeeklyLimitUSD": weeklyLimit as Any? ?? NSNull(),
            "openRouterMonthlyLimitUSD": monthlyLimit as Any? ?? NSNull(),
        ]

        return [
            "modelRoles": modelRolesDict,
            "enabledModels": snapshot.enabledModels,
            "modelProviderOrder": snapshot.modelProviderOrder,
            "modelOverrides": overridesDict,
            "compactionModelThresholds": compactionThresholdsDict,
            "darkTheme": snapshot.appearance.darkTheme,
            "lightTheme": snapshot.appearance.lightTheme,
            "composerShape": snapshot.appearance.composerShape.rawValue,
            "symbolPreset": snapshot.appearance.symbolPreset.rawValue,
            "hideThinkingBlock": hideThinkingBlock,
            "sessionWarnCost": warnCost as Any? ?? NSNull(),
            "sessionMaxCost": maxCost as Any? ?? NSNull(),
            "agentSoftRequestBudget": softBudgetDict,
            "disabledAgents": disabledAgents.sorted(),
            "approvalMode": snapshot.approvalMode.rawValue,
            "statusline": statuslinePayload,
            "reloadDiscovery": reloadDiscovery,
        ]
    }

    // MARK: - Internal Helpers

    private func loadConfigDocumentUnlocked() throws -> OmpYAMLCodec.TopLevelDocument {
        let url = try resolveConfinedFile("config.yml")
        guard FileManager.default.fileExists(atPath: url.path) else {
            return OmpYAMLCodec.TopLevelDocument(leadingLines: [], sections: [])
        }
        let raw = try String(contentsOf: url, encoding: .utf8)
        return OmpYAMLCodec.splitTopLevelDocument(raw)
    }

    private func writeConfigDocumentUnlocked(_ doc: OmpYAMLCodec.TopLevelDocument) throws {
        let url = try resolveConfinedFile("config.yml")
        var chunks: [String] = []
        if !doc.leadingLines.isEmpty {
            chunks.append(doc.leadingLines.joined(separator: "\n"))
        }
        for section in doc.sections {
            let trimmed = section.rawBlock.trimmingCharacters(in: .newlines)
            if !trimmed.isEmpty {
                chunks.append(trimmed)
            }
        }
        if chunks.isEmpty {
            try atomicWriteText("", to: url)
        } else {
            let text = chunks.joined(separator: "\n\n") + "\n"
            try atomicWriteText(text, to: url)
        }
    }

    private func parseConfigNodeUnlocked(from doc: OmpYAMLCodec.TopLevelDocument) throws -> OmpYAMLNode {
        var entries: [(key: String, value: OmpYAMLNode)] = []
        for section in doc.sections {
            let parsed = try OmpYAMLCodec.parse(section.rawBlock)
            if let value = parsed.value(forKey: section.key) {
                entries.append((section.key, value))
            }
        }
        return .mapping(entries)
    }

    private func parseSectionNode(in doc: OmpYAMLCodec.TopLevelDocument, key: String) throws -> OmpYAMLNode? {
        guard let section = doc.sections.first(where: { $0.key == key }) else {
            return nil
        }
        let parsed = try OmpYAMLCodec.parse(section.rawBlock)
        return parsed.value(forKey: key)
    }

    private func updateSection(
        in doc: inout OmpYAMLCodec.TopLevelDocument,
        key: String,
        node: OmpYAMLNode?
    ) {
        if let firstIdx = doc.sections.firstIndex(where: { $0.key == key }) {
            if let node {
                let rawBlock = OmpYAMLCodec.serialize(.mapping([(key, node)]))
                doc.sections[firstIdx] = OmpYAMLCodec.TopLevelSection(key: key, rawBlock: rawBlock)
                var writeIdx = firstIdx + 1
                while writeIdx < doc.sections.count {
                    if doc.sections[writeIdx].key == key {
                        doc.sections.remove(at: writeIdx)
                    } else {
                        writeIdx += 1
                    }
                }
            } else {
                doc.sections.removeAll { $0.key == key }
            }
        } else if let node {
            let rawBlock = OmpYAMLCodec.serialize(.mapping([(key, node)]))
            doc.sections.append(OmpYAMLCodec.TopLevelSection(key: key, rawBlock: rawBlock))
        }
    }

    private func syncAgentTaskSettingsUnlocked(
        slug: String,
        softRequestBudget: Int?,
        isDisabled: Bool
    ) throws {
        var doc = try loadConfigDocumentUnlocked()
        var taskNode = try parseSectionNode(in: doc, key: "task") ?? .mapping([])

        var budgetsNode = taskNode.value(forKey: "agentSoftRequestBudget") ?? .mapping([])
        if let budget = softRequestBudget, budget >= 0 {
            budgetsNode.setValue(.int(budget), forKey: slug)
        } else {
            budgetsNode.setValue(nil, forKey: slug)
        }
        let isBudgetsEmpty = budgetsNode.mappingEntries?.isEmpty ?? true
        taskNode.setValue(isBudgetsEmpty ? nil : budgetsNode, forKey: "agentSoftRequestBudget")

        var disabledList = parseStringArray(taskNode.value(forKey: "disabledAgents"))
        disabledList.removeAll { $0.caseInsensitiveCompare(slug) == .orderedSame }
        if isDisabled {
            disabledList.append(slug)
        }
        let sortedDisabled = Array(Set(disabledList)).sorted()
        taskNode.setValue(
            sortedDisabled.isEmpty ? nil : .array(sortedDisabled.map { .string($0) }),
            forKey: "disabledAgents"
        )

        let isTaskEmpty = taskNode.mappingEntries?.isEmpty ?? true
        updateSection(in: &doc, key: "task", node: isTaskEmpty ? nil : taskNode)
        try writeConfigDocumentUnlocked(doc)
    }

    private func parseModelRoles(from configNode: OmpYAMLNode) -> [OmpModelRoleAssignment] {
        guard let entries = configNode.value(forKey: "modelRoles")?.mappingEntries else {
            return []
        }
        return entries.compactMap { entry in
            guard let rawVal = entry.value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawVal.isEmpty
            else {
                return nil
            }
            return OmpModelRoleAssignment.parse(role: entry.key, value: rawVal)
        }
    }

    private func parseStringArray(_ node: OmpYAMLNode?) -> [String] {
        guard let node else { return [] }
        if let items = node.arrayValues {
            return items.compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if let str = node.stringValue {
            return str.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        return []
    }

    private func parseCompactionThresholds(from configNode: OmpYAMLNode) -> [String: String] {
        guard let entries = configNode.value(forKey: "compaction")?.value(forKey: "modelThresholds")?.mappingEntries else {
            return [:]
        }
        var result: [String: String] = [:]
        for (key, value) in entries {
            if let str = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty {
                result[key] = str
            }
        }
        return result
    }

    private func parseAgentBudgets(from taskNode: OmpYAMLNode?) -> [String: Int] {
        guard let entries = taskNode?.value(forKey: "agentSoftRequestBudget")?.mappingEntries else {
            return [:]
        }
        var result: [String: Int] = [:]
        for (key, value) in entries {
            if let budget = value.intValue, budget >= 0 {
                result[key.lowercased()] = budget
            }
        }
        return result
    }

    private func loadModelOverridesUnlocked(compactionThresholds: [String: String]) throws -> [OmpModelOverride] {
        let modelsURL = try resolveConfinedFile("models.yml")
        var byID: [String: OmpModelOverride] = [:]

        if FileManager.default.fileExists(atPath: modelsURL.path) {
            let raw = try String(contentsOf: modelsURL, encoding: .utf8)
            let root = try OmpYAMLCodec.parse(raw)
            if let providers = root.value(forKey: "providers")?.mappingEntries {
                for (providerKey, providerNode) in providers {
                    guard let overrides = providerNode.value(forKey: "modelOverrides")?.mappingEntries else {
                        continue
                    }
                    for (modelID, overrideNode) in overrides {
                        let costNode = overrideNode.value(forKey: "cost")
                        let id = "\(providerKey)/\(modelID)"
                        byID[id] = OmpModelOverride(
                            providerKey: providerKey,
                            modelID: modelID,
                            contextWindow: overrideNode.value(forKey: "contextWindow")?.intValue,
                            maxTokens: overrideNode.value(forKey: "maxTokens")?.intValue,
                            reasoning: overrideNode.value(forKey: "reasoning")?.boolValue,
                            inputCostPerMillion: costNode?.value(forKey: "input")?.doubleValue,
                            outputCostPerMillion: costNode?.value(forKey: "output")?.doubleValue,
                            cacheReadCostPerMillion: costNode?.value(forKey: "cacheRead")?.doubleValue,
                            cacheWriteCostPerMillion: costNode?.value(forKey: "cacheWrite")?.doubleValue,
                            compactionThreshold: compactionThresholds[id]
                        )
                    }
                }
            }
        }

        // Merge any compaction thresholds for models that don't have entries in models.yml.
        for (key, threshold) in compactionThresholds where byID[key] == nil {
            if let slashIdx = key.firstIndex(of: "/") {
                let providerKey = String(key[..<slashIdx])
                let modelID = String(key[key.index(after: slashIdx)...])
                if !providerKey.isEmpty, !modelID.isEmpty {
                    byID[key] = OmpModelOverride(
                        providerKey: providerKey,
                        modelID: modelID,
                        compactionThreshold: threshold
                    )
                }
            }
        }

        return byID.values.sorted { $0.id < $1.id }
    }

    private func loadAgentsUnlocked(
        budgets: [String: Int],
        disabledSet: Set<String>
    ) throws -> [OmpCustomAgentSpec] {
        var specs: [OmpCustomAgentSpec] = []
        for slug in try listMarkdownSlugsUnlocked(subdirectory: "agents") {
            let url = try resolveConfinedFile("agents/\(slug).md")
            let raw = try String(contentsOf: url, encoding: .utf8)
            let (frontmatter, body) = try OmpYAMLCodec.parseFrontmatterDocument(raw)

            let name = frontmatter.value(forKey: "name")?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? slug
            let description = frontmatter.value(forKey: "description")?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let models = parseStringArray(frontmatter.value(forKey: "model"))

            let rawThinking = (frontmatter.value(forKey: "thinkingLevel") ?? frontmatter.value(forKey: "thinking-level"))?
                .stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let thinkingLevel = rawThinking.flatMap(OmpThinkingLevel.init(rawValue:))

            let toolsNode = frontmatter.value(forKey: "tools")
            let tools: [String]? = toolsNode.map { parseStringArray($0) }

            let spawnsMode: OmpAgentSpawnsMode = {
                guard let spawnsNode = frontmatter.value(forKey: "spawns") else {
                    return .none
                }
                if let boolVal = spawnsNode.boolValue {
                    return boolVal ? .all : .none
                }
                if case let .string(s) = spawnsNode {
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed == "*" { return .all }
                    if trimmed.isEmpty || trimmed.lowercased() == "none" { return .none }
                    let list = trimmed.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    return list.isEmpty ? .none : .allowlist(list)
                }
                let list = parseStringArray(spawnsNode)
                return list.isEmpty ? .none : .allowlist(list)
            }()

            let memoryEnabled = (frontmatter.value(forKey: "memory") ?? frontmatter.value(forKey: "memoryEnabled"))?.boolValue
            let lowerSlug = slug.lowercased()
            let softBudget = budgets[lowerSlug] ?? budgets[name.lowercased()]
            let isDisabled = disabledSet.contains(lowerSlug) || disabledSet.contains(name.lowercased())

            specs.append(
                OmpCustomAgentSpec(
                    slug: slug,
                    name: name,
                    description: description,
                    models: models,
                    thinkingLevel: thinkingLevel,
                    tools: tools,
                    spawnsMode: spawnsMode,
                    memoryEnabled: memoryEnabled,
                    softRequestBudget: softBudget,
                    isDisabled: isDisabled,
                    systemPrompt: body
                )
            )
        }
        return specs.sorted { $0.slug < $1.slug }
    }

    private func loadSkillsUnlocked() throws -> [OmpSkillDocument] {
        var bySlug: [String: OmpSkillDocument] = [:]
        for entry in try listSkillRelativePathsUnlocked() {
            let url = try resolveConfinedFile(entry.relativePath)
            let raw = try String(contentsOf: url, encoding: .utf8)
            let (frontmatter, body) = try OmpYAMLCodec.parseFrontmatterDocument(raw)

            let name = frontmatter.value(forKey: "name")?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? entry.slug
            let description = frontmatter.value(forKey: "description")?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let enabled = frontmatter.value(forKey: "enabled")?.boolValue ?? true

            let doc = OmpSkillDocument(
                slug: entry.slug,
                name: name,
                description: description,
                enabled: enabled,
                body: body
            )
            // Prefer directory-based skills/<slug>/SKILL.md over flat skills/<slug>.md.
            if entry.isDirectorySkill || bySlug[entry.slug] == nil {
                bySlug[entry.slug] = doc
            }
        }
        return bySlug.values.sorted { $0.slug < $1.slug }
    }

    private func loadPromptsUnlocked() throws -> [OmpPromptTemplateDocument] {
        var prompts: [OmpPromptTemplateDocument] = []
        for slug in try listMarkdownSlugsUnlocked(subdirectory: "prompts") {
            let url = try resolveConfinedFile("prompts/\(slug).md")
            let raw = try String(contentsOf: url, encoding: .utf8)
            let (frontmatter, body) = try OmpYAMLCodec.parseFrontmatterDocument(raw)
            let description = frontmatter.value(forKey: "description")?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            prompts.append(
                OmpPromptTemplateDocument(
                    slug: slug,
                    description: description,
                    body: body
                )
            )
        }
        return prompts.sorted { $0.slug < $1.slug }
    }

    private func loadProfileExtensionUnlocked() throws -> VibeArborOmpProfileExtension {
        let url = try resolveConfinedFile("vibearbor-profile.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            return VibeArborOmpProfileExtension()
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(VibeArborOmpProfileExtension.self, from: data)
    }

    private func writeProfileExtensionUnlocked(_ profile: VibeArborOmpProfileExtension) throws {
        let url = try resolveConfinedFile("vibearbor-profile.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(profile)
        try atomicWriteData(data, to: url)
    }

    private func parseApprovalMode(from configNode: OmpYAMLNode) -> OmpApprovalMode {
        guard let raw = configNode.value(forKey: "tools")?
            .value(forKey: "approvalMode")?
            .stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            !raw.isEmpty
        else {
            return .defaultMode
        }
        return OmpApprovalMode(rawValue: raw) ?? .defaultMode
    }

    private func parseAppearance(
        from configNode: OmpYAMLNode,
        profileExtension: VibeArborOmpProfileExtension
    ) -> OmpTUIAppearanceConfig {
        let themeNode = configNode.value(forKey: "theme")
        let darkTheme = themeNode?.value(forKey: "dark")?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let lightTheme = themeNode?.value(forKey: "light")?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

        let composerRaw = configNode.value(forKey: "composer")?
            .value(forKey: "shape")?
            .stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let composerShape = composerRaw.flatMap(OmpComposerShape.init(rawValue:)) ?? .band

        let symbolRaw = configNode.value(forKey: "symbolPreset")?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let symbolPreset = symbolRaw.flatMap(OmpSymbolPreset.init(rawValue:)) ?? .nerd
        let hideThinking = configNode.value(forKey: "hideThinkingBlock")?.boolValue ?? false

        let sessionNode = configNode.value(forKey: "session")
        let (warnCost, maxCost) = Self.sanitizeSessionCostCaps(
            warn: sessionNode?.value(forKey: "warnCost")?.doubleValue,
            max: sessionNode?.value(forKey: "maxCost")?.doubleValue
        )

        let resolvedDark = if let darkTheme, !darkTheme.isEmpty { darkTheme } else { "titanium" }
        let resolvedLight = if let lightTheme, !lightTheme.isEmpty { lightTheme } else { "light" }

        return OmpTUIAppearanceConfig(
            statuslinePreset: profileExtension.statuslinePreset,
            darkTheme: resolvedDark,
            lightTheme: resolvedLight,
            composerShape: composerShape,
            symbolPreset: symbolPreset,
            hideThinkingBlock: hideThinking,
            sessionWarnCostUSD: warnCost,
            sessionMaxCostUSD: maxCost,
            openRouterWeeklyLimitUSD: Self.positiveFiniteOrNil(profileExtension.openRouterWeeklyLimitUSD),
            openRouterMonthlyLimitUSD: Self.positiveFiniteOrNil(profileExtension.openRouterMonthlyLimitUSD)
        )
    }

    private func listMarkdownSlugsUnlocked(subdirectory: String) throws -> [String] {
        let agentDir = try canonicalAgentDirectoryIfExistsOrPlanned()
        let dirURL = agentDir.appendingPathComponent(subdirectory, isDirectory: true)
        var dirStat = stat()
        guard lstat(dirURL.path, &dirStat) == 0 else { return [] }
        if (dirStat.st_mode & S_IFMT) == S_IFLNK {
            throw OmpConfigError.symlinkRejected(dirURL.path)
        }
        guard (dirStat.st_mode & S_IFMT) == S_IFDIR else { return [] }

        let entries = try FileManager.default.contentsOfDirectory(atPath: dirURL.path).sorted()
        var slugs: [String] = []
        for entry in entries where entry.hasSuffix(".md") {
            let candidate = dirURL.appendingPathComponent(entry, isDirectory: false)
            var st = stat()
            guard lstat(candidate.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG
            else {
                continue
            }
            let rawSlug = String(entry.dropLast(3))
            if let valid = try? Self.validateSlug(rawSlug) {
                if subdirectory == "agents" && Self.reservedAgentNames.contains(valid) {
                    continue
                }
                slugs.append(valid)
            }
        }
        return slugs
    }

    private struct SkillFileEntry {
        let slug: String
        let relativePath: String
        let isDirectorySkill: Bool
    }

    private func listSkillRelativePathsUnlocked() throws -> [SkillFileEntry] {
        let agentDir = try canonicalAgentDirectoryIfExistsOrPlanned()
        let skillsDir = agentDir.appendingPathComponent("skills", isDirectory: true)
        var dirStat = stat()
        guard lstat(skillsDir.path, &dirStat) == 0 else { return [] }
        if (dirStat.st_mode & S_IFMT) == S_IFLNK {
            throw OmpConfigError.symlinkRejected(skillsDir.path)
        }
        guard (dirStat.st_mode & S_IFMT) == S_IFDIR else { return [] }

        let children = try FileManager.default.contentsOfDirectory(atPath: skillsDir.path).sorted()
        var results: [SkillFileEntry] = []

        for child in children {
            let childURL = skillsDir.appendingPathComponent(child, isDirectory: false)
            var st = stat()
            guard lstat(childURL.path, &st) == 0 else { continue }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFLNK { continue }

            if kind == S_IFDIR {
                guard let slug = try? Self.validateSlug(child) else { continue }
                let skillMD = childURL.appendingPathComponent("SKILL.md", isDirectory: false)
                var skillStat = stat()
                if lstat(skillMD.path, &skillStat) == 0 && (skillStat.st_mode & S_IFMT) == S_IFREG {
                    results.append(
                        SkillFileEntry(
                            slug: slug,
                            relativePath: "skills/\(slug)/SKILL.md",
                            isDirectorySkill: true
                        )
                    )
                }
            } else if kind == S_IFREG && child.hasSuffix(".md") {
                let rawSlug = String(child.dropLast(3))
                if let slug = try? Self.validateSlug(rawSlug) {
                    results.append(
                        SkillFileEntry(
                            slug: slug,
                            relativePath: "skills/\(child)",
                            isDirectorySkill: false
                        )
                    )
                }
            }
        }
        return results
    }

    private func atomicWriteText(_ text: String, to fileURL: URL) throws {
        try atomicWriteData(Data(text.utf8), to: fileURL)
    }

    private func atomicWriteData(_ data: Data, to fileURL: URL) throws {
        let parentDir = fileURL.deletingLastPathComponent()
        _ = try ensureDirectoryConfined(parentDir)
        var st = stat()
        if lstat(fileURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
            throw OmpConfigError.symlinkRejected(fileURL.path)
        }
        do {
            try data.write(to: fileURL, options: .atomic)
        } catch {
            throw OmpConfigError.ioFailure("Failed writing '\(fileURL.lastPathComponent)': \(error.localizedDescription)")
        }
    }

    private func removeFileIfExists(_ fileURL: URL) throws {
        var st = stat()
        guard lstat(fileURL.path, &st) == 0 else { return }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw OmpConfigError.symlinkRejected(fileURL.path)
        }
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch {
            throw OmpConfigError.ioFailure("Failed deleting '\(fileURL.lastPathComponent)': \(error.localizedDescription)")
        }
    }

    private static func positiveFiniteOrNil(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    private static func sanitizeSessionCostCaps(warn: Double?, max: Double?) -> (warn: Double?, max: Double?) {
        let validMax = positiveFiniteOrNil(max)
        var validWarn = positiveFiniteOrNil(warn)
        if let w = validWarn, let m = validMax, w > m {
            validWarn = m
        }
        return (validWarn, validMax)
    }
}

// MARK: - WorkspaceAgentsDocStore

/// Template descriptor for initializing workspace `AGENTS.md` or `CLAUDE.md` files.
public struct WorkspaceAgentsDocTemplate: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let summary: String
    public let content: String

    public init(id: String, name: String, summary: String, content: String) {
        self.id = id
        self.name = name
        self.summary = summary
        self.content = content
    }
}

/// Safe, atomic read/write manager for workspace-root `AGENTS.md` and `CLAUDE.md` files.
public final class WorkspaceAgentsDocStore: @unchecked Sendable {
    private let lock = NSLock()
    private let protectedDBURL: URL

    public static let templates: [WorkspaceAgentsDocTemplate] = [
        WorkspaceAgentsDocTemplate(
            id: "typescript-react-vite",
            name: "TypeScript / React + Vite",
            summary: "Strict TypeScript, React hooks hygiene, Vitest, and Vite build checks.",
            content: """
            # AGENTS.md — TypeScript / React + Vite

            ## Engineering Rules
            - Use strict TypeScript (`strict: true`); never introduce `any` or unchecked `as` casts.
            - Keep business logic in pure modules/hooks outside presentational components.
            - Co-locate unit tests using Vitest + Testing Library for every new feature or bug fix.

            ## Verification
            - Typecheck: `bun run typecheck`
            - Lint: `bun run lint`
            - Tests: `bun run test`
            """
        ),
        WorkspaceAgentsDocTemplate(
            id: "bun-monorepo",
            name: "Bun Monorepo",
            summary: "Workspace package boundaries, shared contracts, and Bun test conventions.",
            content: """
            # AGENTS.md — Bun Monorepo

            ## Architecture
            - Keep shared types and validation schemas in `packages/contracts`; avoid circular workspace imports.
            - Prefer workspace protocol dependencies (`workspace:*`) and deterministic scripts.
            - Never commit `.env` files, API keys, or local build artifacts.

            ## Verification
            - `bun test`
            - `bun run build`
            """
        ),
        WorkspaceAgentsDocTemplate(
            id: "minimal-strict-rules",
            name: "Minimal Strict Rules",
            summary: "Compact guardrails focused on safety, diff minimalism, and test verification.",
            content: """
            # AGENTS.md

            - Read relevant files and tests before modifying code.
            - Keep changes focused; never touch unrelated files or commit secrets.
            - Add or update automated tests for every behavioral change and report exact command results.
            """
        ),
    ]

    public init(appGroupContainer: AppGroupContainer = AppGroupContainer()) {
        let rawDB = appGroupContainer.layoutURLs().db
        self.protectedDBURL = ACPPermissionPolicy.canonicalizePath(rawDB.path, relativeTo: nil)
            ?? rawDB.standardizedFileURL
    }

    public init(protectedDBURL: URL) {
        self.protectedDBURL = ACPPermissionPolicy.canonicalizePath(protectedDBURL.path, relativeTo: nil)
            ?? protectedDBURL.standardizedFileURL
    }

    public func loadDocument(kind: WorkspaceAgentsDocKind, worktreeRoot: String) throws -> String? {
        try lock.withLock {
            let targetURL = try resolveSafeDocumentURL(kind: kind, worktreeRoot: worktreeRoot)
            var st = stat()
            guard lstat(targetURL.path, &st) == 0 else {
                return nil
            }
            guard (st.st_mode & S_IFMT) == S_IFREG else {
                throw OmpConfigError.invalidPath("Expected regular file at \(targetURL.path)")
            }
            return try String(contentsOf: targetURL, encoding: .utf8)
        }
    }

    public func saveDocument(kind: WorkspaceAgentsDocKind, content: String, worktreeRoot: String) throws {
        try lock.withLock {
            let targetURL = try resolveSafeDocumentURL(kind: kind, worktreeRoot: worktreeRoot)
            do {
                try Data(content.utf8).write(to: targetURL, options: .atomic)
            } catch {
                throw OmpConfigError.ioFailure("Failed writing \(kind.rawValue): \(error.localizedDescription)")
            }
        }
    }

    public func deleteDocument(kind: WorkspaceAgentsDocKind, worktreeRoot: String) throws {
        try lock.withLock {
            let targetURL = try resolveSafeDocumentURL(kind: kind, worktreeRoot: worktreeRoot)
            var st = stat()
            guard lstat(targetURL.path, &st) == 0 else { return }
            do {
                try FileManager.default.removeItem(at: targetURL)
            } catch {
                throw OmpConfigError.ioFailure("Failed deleting \(kind.rawValue): \(error.localizedDescription)")
            }
        }
    }

    public func documentExists(kind: WorkspaceAgentsDocKind, worktreeRoot: String) -> Bool {
        lock.withLock {
            guard let targetURL = try? resolveSafeDocumentURL(kind: kind, worktreeRoot: worktreeRoot) else {
                return false
            }
            var st = stat()
            guard lstat(targetURL.path, &st) == 0 else { return false }
            return (st.st_mode & S_IFMT) == S_IFREG
        }
    }

    private func resolveSafeDocumentURL(kind: WorkspaceAgentsDocKind, worktreeRoot: String) throws -> URL {
        let trimmedRoot = worktreeRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRoot.isEmpty,
              trimmedRoot.hasPrefix("/"),
              !trimmedRoot.contains("\0"),
              !trimmedRoot.contains("\\"),
              !trimmedRoot.split(separator: "/").contains("..")
        else {
            throw OmpConfigError.invalidPath(worktreeRoot)
        }
        guard let canonicalWorktree = ACPPermissionPolicy.canonicalizePath(trimmedRoot, relativeTo: nil) else {
            throw OmpConfigError.invalidPath(worktreeRoot)
        }
        if isInsideProtectedDB(canonicalWorktree) {
            throw OmpConfigError.pathEscapesSandbox(canonicalWorktree.path)
        }

        var rootStat = stat()
        guard lstat(canonicalWorktree.path, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR
        else {
            throw OmpConfigError.invalidPath("Worktree root is not an existing directory: \(canonicalWorktree.path)")
        }

        let lexicalTarget = canonicalWorktree.appendingPathComponent(kind.rawValue, isDirectory: false)
        var leafStat = stat()
        if lstat(lexicalTarget.path, &leafStat) == 0 {
            if (leafStat.st_mode & S_IFMT) == S_IFLNK {
                throw OmpConfigError.symlinkRejected(lexicalTarget.path)
            }
            if (leafStat.st_mode & S_IFMT) == S_IFDIR {
                throw OmpConfigError.invalidPath("Target '\(kind.rawValue)' is a directory.")
            }
        }

        guard let resolvedTarget = ACPPermissionPolicy.canonicalizePath(kind.rawValue, relativeTo: canonicalWorktree),
              isPath(resolvedTarget, insideDirectory: canonicalWorktree),
              !isInsideProtectedDB(resolvedTarget)
        else {
            throw OmpConfigError.pathEscapesSandbox(lexicalTarget.path)
        }

        return resolvedTarget
    }

    private func isInsideProtectedDB(_ candidate: URL) -> Bool {
        if isPath(candidate, insideDirectory: protectedDBURL) {
            return true
        }
        let path = Self.normalizeSystemPrefix(candidate.path).lowercased()
        return path.contains("/vibearborinternal.noindex/db/") || path.hasSuffix("/vibearborinternal.noindex/db")
    }

    private func isPath(_ candidate: URL, insideDirectory directory: URL) -> Bool {
        let dirPath = Self.normalizeSystemPrefix(directory.path)
        let candPath = Self.normalizeSystemPrefix(candidate.path)
        if candPath == dirPath { return true }
        let prefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        return candPath.hasPrefix(prefix)
    }

    private static func normalizeSystemPrefix(_ path: String) -> String {
        for alias in ["/private/var", "/private/tmp", "/private/etc"] {
            if path == alias || path.hasPrefix(alias + "/") {
                return String(path.dropFirst("/private".count))
            }
        }
        return path
    }
}
