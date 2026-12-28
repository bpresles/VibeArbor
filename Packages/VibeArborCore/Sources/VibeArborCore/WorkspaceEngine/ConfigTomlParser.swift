import Foundation
import VibeArborContracts

public enum ConfigTomlError: Error, LocalizedError, Sendable, Equatable {
    case syntaxError(line: Int, message: String)
    case unknownSection(section: String, line: Int)
    case unknownKey(section: String, key: String, line: Int)
    case invalidIdentifier(section: String, name: String, line: Int)
    case invalidValueType(section: String, key: String, expected: String, line: Int)
    case missingRequiredKey(section: String, key: String)

    public var errorDescription: String? {
        switch self {
        case let .syntaxError(line, message):
            return "TOML syntax error at line \(line): \(message)"
        case let .unknownSection(section, line):
            return "Unknown TOML section '[\(section)]' at line \(line)."
        case let .unknownKey(section, key, line):
            return "Unknown key '\(key)' in section '[\(section)]' at line \(line)."
        case let .invalidIdentifier(section, name, line):
            return "Invalid identifier '\(name)' in section '[\(section)]' at line \(line); must match ^[a-z][a-z0-9_]*$."
        case let .invalidValueType(section, key, expected, line):
            return "Invalid value for '\(key)' in section '[\(section)]' at line \(line); expected \(expected)."
        case let .missingRequiredKey(section, key):
            return "Missing required key '\(key)' in section '[\(section)]'."
        }
    }
}

/// Parses and loads `.vibearbor/config.toml`, `.paradev/config.toml`, or `.superset/config.toml`.
public enum ConfigTomlParser {
    private static let priorityFolders: [(folder: String, source: WorkspaceConfigSource)] = [
        (".vibearbor", .vibearbor),
        (".paradev", .paradev),
        (".superset", .superset),
    ]

    /// Loads workspace config from `repoRoot` in priority order: `.vibearbor` > `.paradev` > `.superset`.
    /// If a sibling `config.local.toml` exists in the winning config directory, it is merged over `config.toml`.
    public static func load(from repoRoot: URL) throws -> WorkspaceConfig? {
        let fileManager = FileManager.default
        for entry in priorityFolders {
            let folderURL = repoRoot.appendingPathComponent(entry.folder, isDirectory: true)
            let configURL = folderURL.appendingPathComponent("config.toml", isDirectory: false)
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: configURL.path, isDirectory: &isDir), !isDir.boolValue else {
                continue
            }

            let baseToml = try String(contentsOf: configURL, encoding: .utf8)
            let localURL = folderURL.appendingPathComponent("config.local.toml", isDirectory: false)
            var localIsDir: ObjCBool = false
            let localToml: String?
            if fileManager.fileExists(atPath: localURL.path, isDirectory: &localIsDir), !localIsDir.boolValue {
                localToml = try String(contentsOf: localURL, encoding: .utf8)
            } else {
                localToml = nil
            }
            return try parse(toml: baseToml, source: entry.source, localOverrideToml: localToml)
        }
        return nil
    }

    /// Parses a TOML configuration string and optionally merges a `config.local.toml` override string.
    public static func parse(
        toml: String,
        source: WorkspaceConfigSource,
        localOverrideToml: String? = nil
    ) throws -> WorkspaceConfig {
        var state = try parseDocument(toml)
        if let localOverrideToml {
            let localState = try parseDocument(localOverrideToml)
            state.merge(overridingWith: localState)
        }
        return try state.buildWorkspaceConfig(source: source)
    }

    // MARK: - Intermediate Mutable Representation

    private enum SectionTarget {
        case command(name: String, isLocal: Bool)
        case terminal(name: String)
        case port(name: String)

        var displayName: String {
            switch self {
            case let .command(name, isLocal):
                return isLocal ? "\(name).local" : name
            case let .terminal(name):
                return "terminals.\(name)"
            case let .port(name):
                return "ports.\(name)"
            }
        }
    }

    private struct MutableCommandSection {
        var run: [String]?
        var cwd: String?

        mutating func merge(from other: MutableCommandSection) {
            if let run = other.run {
                self.run = run
            }
            if let cwd = other.cwd {
                self.cwd = cwd
            }
        }
    }

    private struct MutableTerminalSection {
        var run: String?
        var cwd: String?
        var isDefault: Bool?

        mutating func merge(from other: MutableTerminalSection) {
            if let run = other.run {
                self.run = run
            }
            if let cwd = other.cwd {
                self.cwd = cwd
            }
            if let isDefault = other.isDefault {
                self.isDefault = isDefault
            }
        }
    }

    private struct MutablePortSection {
        var defaultPort: UInt16?
        var label: String?
        var preview: Bool?

        mutating func merge(from other: MutablePortSection) {
            if let defaultPort = other.defaultPort {
                self.defaultPort = defaultPort
            }
            if let label = other.label {
                self.label = label
            }
            if let preview = other.preview {
                self.preview = preview
            }
        }
    }

    private struct ParsedDocument {
        var commands: [String: MutableCommandSection] = [:]
        var terminals: [String: MutableTerminalSection] = [:]
        var ports: [String: MutablePortSection] = [:]

        mutating func merge(overridingWith local: ParsedDocument) {
            for (name, section) in local.commands {
                var existing = commands[name] ?? MutableCommandSection()
                existing.merge(from: section)
                commands[name] = existing
            }
            for (name, section) in local.terminals {
                var existing = terminals[name] ?? MutableTerminalSection()
                existing.merge(from: section)
                terminals[name] = existing
            }
            for (name, section) in local.ports {
                var existing = ports[name] ?? MutablePortSection()
                existing.merge(from: section)
                ports[name] = existing
            }
        }

        func buildWorkspaceConfig(source: WorkspaceConfigSource) throws -> WorkspaceConfig {
            let install = commands["install"].map {
                CommandSectionConfig(run: $0.run ?? [], cwd: $0.cwd)
            }
            let setup = commands["setup"].map {
                CommandSectionConfig(run: $0.run ?? [], cwd: $0.cwd)
            }
            let archive = commands["archive"].map {
                CommandSectionConfig(run: $0.run ?? [], cwd: $0.cwd)
            }

            var builtTerminals: [String: TerminalConfig] = [:]
            for (name, raw) in terminals {
                guard let run = raw.run else {
                    throw ConfigTomlError.missingRequiredKey(section: "terminals.\(name)", key: "run")
                }
                builtTerminals[name] = TerminalConfig(
                    run: run,
                    cwd: raw.cwd,
                    isDefault: raw.isDefault ?? false
                )
            }

            var builtPorts: [String: PortConfig] = [:]
            for (name, raw) in ports {
                guard let defaultPort = raw.defaultPort else {
                    throw ConfigTomlError.missingRequiredKey(section: "ports.\(name)", key: "default")
                }
                builtPorts[name] = PortConfig(
                    defaultPort: defaultPort,
                    label: raw.label,
                    preview: raw.preview ?? false
                )
            }

            return WorkspaceConfig(
                source: source,
                install: install,
                setup: setup,
                archive: archive,
                terminals: builtTerminals,
                ports: builtPorts
            )
        }
    }

    private enum TomlValue {
        case string(String)
        case stringArray([String])
        case bool(Bool)
        case int(Int)
    }

    // MARK: - Parser Implementation

    private static func parseDocument(_ text: String) throws -> ParsedDocument {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        var baseCommands: [String: MutableCommandSection] = [:]
        var localCommands: [String: MutableCommandSection] = [:]
        var terminals: [String: MutableTerminalSection] = [:]
        var ports: [String: MutablePortSection] = [:]

        var currentSection: SectionTarget?
        var index = 0

        while index < lines.count {
            let lineNumber = index + 1
            let cleaned = try stripComment(from: lines[index], line: lineNumber)
            let trimmed = cleaned.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                index += 1
                continue
            }

            if trimmed.hasPrefix("[") {
                currentSection = try parseSectionHeader(trimmed, line: lineNumber)
                switch currentSection {
                case let .command(name, isLocal):
                    if isLocal {
                        localCommands[name] = localCommands[name] ?? MutableCommandSection()
                    } else {
                        baseCommands[name] = baseCommands[name] ?? MutableCommandSection()
                    }
                case let .terminal(name):
                    terminals[name] = terminals[name] ?? MutableTerminalSection()
                case let .port(name):
                    ports[name] = ports[name] ?? MutablePortSection()
                case nil:
                    break
                }
                index += 1
                continue
            }

            guard let section = currentSection else {
                throw ConfigTomlError.syntaxError(
                    line: lineNumber,
                    message: "Key-value pair must appear inside a [section] header."
                )
            }

            guard let equalsIdx = findUnquotedCharacter("=", in: trimmed) else {
                throw ConfigTomlError.syntaxError(line: lineNumber, message: "Expected '=' in assignment.")
            }

            let key = String(trimmed[..<equalsIdx]).trimmingCharacters(in: .whitespaces)
            guard isValidKeyToken(key) else {
                throw ConfigTomlError.syntaxError(line: lineNumber, message: "Invalid key '\(key)'.")
            }

            var rhs = String(trimmed[trimmed.index(after: equalsIdx)...]).trimmingCharacters(in: .whitespaces)

            // Handle multiline arrays
            if rhs.hasPrefix("[") && !hasMatchingArrayBracket(in: rhs) {
                var buffer = rhs
                var nextIndex = index + 1
                var foundClosing = false
                while nextIndex < lines.count {
                    let nextLineNum = nextIndex + 1
                    let nextClean = try stripComment(from: lines[nextIndex], line: nextLineNum)
                    let nextTrimmed = nextClean.trimmingCharacters(in: .whitespaces)
                    if !nextTrimmed.isEmpty {
                        buffer += "\n" + nextTrimmed
                    }
                    if hasMatchingArrayBracket(in: buffer) {
                        foundClosing = true
                        index = nextIndex
                        break
                    }
                    nextIndex += 1
                }
                guard foundClosing else {
                    throw ConfigTomlError.syntaxError(line: lineNumber, message: "Unterminated array literal.")
                }
                rhs = buffer
            }

            let value = try parseValue(rhs, line: lineNumber)

            switch section {
            case let .command(name, isLocal):
                var target = isLocal
                    ? (localCommands[name] ?? MutableCommandSection())
                    : (baseCommands[name] ?? MutableCommandSection())
                try applyCommandKey(
                    key: key,
                    value: value,
                    sectionName: section.displayName,
                    line: lineNumber,
                    into: &target
                )
                if isLocal {
                    localCommands[name] = target
                } else {
                    baseCommands[name] = target
                }

            case let .terminal(name):
                var target = terminals[name] ?? MutableTerminalSection()
                try applyTerminalKey(
                    key: key,
                    value: value,
                    sectionName: section.displayName,
                    line: lineNumber,
                    into: &target
                )
                terminals[name] = target

            case let .port(name):
                var target = ports[name] ?? MutablePortSection()
                try applyPortKey(
                    key: key,
                    value: value,
                    sectionName: section.displayName,
                    line: lineNumber,
                    into: &target
                )
                ports[name] = target
            }

            index += 1
        }

        // Merge [x.local] key-by-key over [x] within this document
        var mergedCommands = baseCommands
        for (name, localSection) in localCommands {
            var existing = mergedCommands[name] ?? MutableCommandSection()
            existing.merge(from: localSection)
            mergedCommands[name] = existing
        }

        return ParsedDocument(commands: mergedCommands, terminals: terminals, ports: ports)
    }

    private static func parseSectionHeader(_ trimmed: String, line: Int) throws -> SectionTarget {
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]"), !trimmed.hasPrefix("[[") else {
            throw ConfigTomlError.syntaxError(line: line, message: "Malformed section header '\(trimmed)'.")
        }
        let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        guard !inner.isEmpty else {
            throw ConfigTomlError.syntaxError(line: line, message: "Empty section header.")
        }

        let parts = inner.split(separator: ".", omittingEmptySubsequences: false).map {
            String($0).trimmingCharacters(in: .whitespaces)
        }
        if parts.contains(where: { $0.isEmpty }) {
            throw ConfigTomlError.syntaxError(line: line, message: "Empty segment in section '[\(inner)]'.")
        }

        switch parts.count {
        case 1:
            let name = parts[0]
            if name == "install" || name == "setup" || name == "archive" {
                return .command(name: name, isLocal: false)
            }
            throw ConfigTomlError.unknownSection(section: inner, line: line)

        case 2:
            let prefix = parts[0]
            let second = parts[1]
            if (prefix == "install" || prefix == "setup" || prefix == "archive") && second == "local" {
                return .command(name: prefix, isLocal: true)
            }
            if prefix == "terminals" {
                guard isValidIdentifier(second) else {
                    throw ConfigTomlError.invalidIdentifier(section: inner, name: second, line: line)
                }
                return .terminal(name: second)
            }
            if prefix == "ports" {
                guard isValidIdentifier(second) else {
                    throw ConfigTomlError.invalidIdentifier(section: inner, name: second, line: line)
                }
                return .port(name: second)
            }
            throw ConfigTomlError.unknownSection(section: inner, line: line)

        default:
            throw ConfigTomlError.unknownSection(section: inner, line: line)
        }
    }

    private static func applyCommandKey(
        key: String,
        value: TomlValue,
        sectionName: String,
        line: Int,
        into section: inout MutableCommandSection
    ) throws {
        switch key {
        case "run":
            switch value {
            case let .string(str):
                section.run = [str]
            case let .stringArray(arr):
                section.run = arr
            case .bool, .int:
                throw ConfigTomlError.invalidValueType(
                    section: sectionName,
                    key: key,
                    expected: "string or array of strings",
                    line: line
                )
            }
        case "cwd":
            guard case let .string(str) = value else {
                throw ConfigTomlError.invalidValueType(section: sectionName, key: key, expected: "string", line: line)
            }
            section.cwd = str
        default:
            throw ConfigTomlError.unknownKey(section: sectionName, key: key, line: line)
        }
    }

    private static func applyTerminalKey(
        key: String,
        value: TomlValue,
        sectionName: String,
        line: Int,
        into section: inout MutableTerminalSection
    ) throws {
        switch key {
        case "run":
            guard case let .string(str) = value else {
                throw ConfigTomlError.invalidValueType(section: sectionName, key: key, expected: "string", line: line)
            }
            section.run = str
        case "cwd":
            guard case let .string(str) = value else {
                throw ConfigTomlError.invalidValueType(section: sectionName, key: key, expected: "string", line: line)
            }
            section.cwd = str
        case "default":
            guard case let .bool(flag) = value else {
                throw ConfigTomlError.invalidValueType(section: sectionName, key: key, expected: "boolean", line: line)
            }
            section.isDefault = flag
        default:
            throw ConfigTomlError.unknownKey(section: sectionName, key: key, line: line)
        }
    }

    private static func applyPortKey(
        key: String,
        value: TomlValue,
        sectionName: String,
        line: Int,
        into section: inout MutablePortSection
    ) throws {
        switch key {
        case "default":
            guard case let .int(num) = value, let port = UInt16(exactly: num), port > 0 else {
                throw ConfigTomlError.invalidValueType(
                    section: sectionName,
                    key: key,
                    expected: "integer port (1...65535)",
                    line: line
                )
            }
            section.defaultPort = port
        case "label":
            guard case let .string(str) = value else {
                throw ConfigTomlError.invalidValueType(section: sectionName, key: key, expected: "string", line: line)
            }
            section.label = str
        case "preview":
            guard case let .bool(flag) = value else {
                throw ConfigTomlError.invalidValueType(section: sectionName, key: key, expected: "boolean", line: line)
            }
            section.preview = flag
        default:
            throw ConfigTomlError.unknownKey(section: sectionName, key: key, line: line)
        }
    }

    // MARK: - Lexing Helpers

    private static func isValidIdentifier(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first else { return false }
        guard first.value >= 97 && first.value <= 122 else { return false } // 'a'...'z'
        for scalar in name.unicodeScalars.dropFirst() {
            let v = scalar.value
            let isLower = v >= 97 && v <= 122
            let isDigit = v >= 48 && v <= 57
            let isUnderscore = v == 95
            if !isLower && !isDigit && !isUnderscore {
                return false
            }
        }
        return true
    }

    private static func isValidKeyToken(_ key: String) -> Bool {
        guard !key.isEmpty else { return false }
        return key.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 65 && v <= 90)
                || (v >= 97 && v <= 122)
                || (v >= 48 && v <= 57)
                || v == 95
                || v == 45
        }
    }

    private static func stripComment(from rawLine: String, line: Int) throws -> String {
        var result = ""
        var inDoubleQuotes = false
        var inSingleQuotes = false
        var escaping = false

        for ch in rawLine {
            if inDoubleQuotes {
                result.append(ch)
                if escaping {
                    escaping = false
                } else if ch == "\\" {
                    escaping = true
                } else if ch == "\"" {
                    inDoubleQuotes = false
                }
            } else if inSingleQuotes {
                result.append(ch)
                if ch == "'" {
                    inSingleQuotes = false
                }
            } else {
                if ch == "#" {
                    break
                } else if ch == "\"" {
                    inDoubleQuotes = true
                    result.append(ch)
                } else if ch == "'" {
                    inSingleQuotes = true
                    result.append(ch)
                } else {
                    result.append(ch)
                }
            }
        }

        if inDoubleQuotes || inSingleQuotes {
            throw ConfigTomlError.syntaxError(line: line, message: "Unterminated string literal.")
        }

        return result
    }

    private static func findUnquotedCharacter(_ target: Character, in text: String) -> String.Index? {
        var inDoubleQuotes = false
        var inSingleQuotes = false
        var escaping = false
        var idx = text.startIndex

        while idx < text.endIndex {
            let ch = text[idx]
            if inDoubleQuotes {
                if escaping {
                    escaping = false
                } else if ch == "\\" {
                    escaping = true
                } else if ch == "\"" {
                    inDoubleQuotes = false
                }
            } else if inSingleQuotes {
                if ch == "'" {
                    inSingleQuotes = false
                }
            } else {
                if ch == "\"" {
                    inDoubleQuotes = true
                } else if ch == "'" {
                    inSingleQuotes = true
                } else if ch == target {
                    return idx
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func hasMatchingArrayBracket(in text: String) -> Bool {
        var inDoubleQuotes = false
        var inSingleQuotes = false
        var escaping = false
        var depth = 0

        for ch in text {
            if inDoubleQuotes {
                if escaping {
                    escaping = false
                } else if ch == "\\" {
                    escaping = true
                } else if ch == "\"" {
                    inDoubleQuotes = false
                }
            } else if inSingleQuotes {
                if ch == "'" {
                    inSingleQuotes = false
                }
            } else {
                if ch == "\"" {
                    inDoubleQuotes = true
                } else if ch == "'" {
                    inSingleQuotes = true
                } else if ch == "[" {
                    depth += 1
                } else if ch == "]" {
                    depth -= 1
                    if depth == 0 {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func parseValue(_ raw: String, line: Int) throws -> TomlValue {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ConfigTomlError.syntaxError(line: line, message: "Missing value after '='.")
        }

        if trimmed.hasPrefix("\"") || trimmed.hasPrefix("'") {
            let (str, endIdx) = try parseStringToken(trimmed, startingAt: trimmed.startIndex, line: line)
            let trailing = trimmed[endIdx...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard trailing.isEmpty else {
                throw ConfigTomlError.syntaxError(line: line, message: "Unexpected trailing characters '\(trailing)'.")
            }
            return .string(str)
        }

        if trimmed.hasPrefix("[") {
            let elements = try parseStringArray(trimmed, line: line)
            return .stringArray(elements)
        }

        if trimmed == "true" {
            return .bool(true)
        }
        if trimmed == "false" {
            return .bool(false)
        }

        let cleanNumber = trimmed.replacingOccurrences(of: "_", with: "")
        if let intVal = Int(cleanNumber) {
            return .int(intVal)
        }

        throw ConfigTomlError.syntaxError(line: line, message: "Unsupported or malformed value '\(trimmed)'.")
    }

    private static func parseStringArray(_ raw: String, line: Int) throws -> [String] {
        guard raw.hasPrefix("[") && raw.hasSuffix("]") else {
            throw ConfigTomlError.syntaxError(line: line, message: "Malformed array literal.")
        }

        var idx = raw.index(after: raw.startIndex)
        let end = raw.index(before: raw.endIndex)
        var items: [String] = []
        var expectValueOrEnd = true

        while idx < end {
            while idx < end && raw[idx].isWhitespaceOrNewline {
                idx = raw.index(after: idx)
            }
            if idx == end {
                break
            }

            if expectValueOrEnd {
                guard raw[idx] == "\"" || raw[idx] == "'" else {
                    throw ConfigTomlError.syntaxError(
                        line: line,
                        message: "Expected string element in array."
                    )
                }
                let (value, nextIdx) = try parseStringToken(raw, startingAt: idx, line: line)
                items.append(value)
                idx = nextIdx
                expectValueOrEnd = false
            } else {
                guard raw[idx] == "," else {
                    throw ConfigTomlError.syntaxError(
                        line: line,
                        message: "Expected ',' between array elements."
                    )
                }
                idx = raw.index(after: idx)
                expectValueOrEnd = true
            }
        }

        return items
    }

    private static func parseStringToken(
        _ source: String,
        startingAt start: String.Index,
        line: Int
    ) throws -> (String, String.Index) {
        let quote = source[start]
        var idx = source.index(after: start)
        var output = ""

        if quote == "'" {
            while idx < source.endIndex {
                let ch = source[idx]
                if ch == "'" {
                    return (output, source.index(after: idx))
                }
                output.append(ch)
                idx = source.index(after: idx)
            }
            throw ConfigTomlError.syntaxError(line: line, message: "Unterminated single-quoted string.")
        }

        var escaping = false
        while idx < source.endIndex {
            let ch = source[idx]
            if escaping {
                switch ch {
                case "\"": output.append("\"")
                case "\\": output.append("\\")
                case "n": output.append("\n")
                case "r": output.append("\r")
                case "t": output.append("\t")
                default:
                    throw ConfigTomlError.syntaxError(line: line, message: "Invalid escape sequence '\\\(ch)'.")
                }
                escaping = false
            } else if ch == "\\" {
                escaping = true
            } else if ch == "\"" {
                return (output, source.index(after: idx))
            } else {
                output.append(ch)
            }
            idx = source.index(after: idx)
        }
        throw ConfigTomlError.syntaxError(line: line, message: "Unterminated double-quoted string.")
    }
}

private extension Character {
    var isWhitespaceOrNewline: Bool {
        self == " " || self == "\t" || self == "\n" || self == "\r"
    }
}
