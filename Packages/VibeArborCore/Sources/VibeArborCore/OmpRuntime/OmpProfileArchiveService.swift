import Darwin
import Foundation
import VibeArborContracts
import zlib

/// Errors raised during `.omp-profile.zip` inspection, export, or import.
public enum OmpProfileArchiveError: Error, LocalizedError, Sendable, Equatable {
    case archiveNotFound(String)
    case archiveTooLarge(bytes: Int, limit: Int)
    case tooManyEntries(count: Int, limit: Int)
    case entryTooLarge(path: String, bytes: Int, limit: Int)
    case totalUncompressedTooLarge(bytes: Int, limit: Int)
    case invalidArchiveFormat(String)
    case unsupportedCompressionMethod(path: String, method: UInt16)
    case encryptedEntryRejected(String)
    case symlinkEntryRejected(String)
    case zipSlipRejected(String)
    case duplicateEntry(String)
    case crcMismatch(path: String)
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case let .archiveNotFound(path):
            return "Profile archive not found at path: \(path)"
        case let .archiveTooLarge(bytes, limit):
            return "Profile archive (\(bytes) bytes) exceeds the \(limit)-byte limit."
        case let .tooManyEntries(count, limit):
            return "Profile archive has \(count) entries, exceeding the \(limit)-entry limit."
        case let .entryTooLarge(path, bytes, limit):
            return "Entry '\(path)' (\(bytes) bytes) exceeds the \(limit)-byte per-file limit."
        case let .totalUncompressedTooLarge(bytes, limit):
            return "Total uncompressed archive size (\(bytes) bytes) exceeds the \(limit)-byte limit."
        case let .invalidArchiveFormat(reason):
            return "Invalid ZIP profile archive: \(reason)"
        case let .unsupportedCompressionMethod(path, method):
            return "Unsupported ZIP compression method (\(method)) for '\(path)'."
        case let .encryptedEntryRejected(path):
            return "Encrypted ZIP entry '\(path)' is not supported."
        case let .symlinkEntryRejected(path):
            return "Symbolic link entry '\(path)' is rejected for security."
        case let .zipSlipRejected(path):
            return "Unsafe archive path '\(path)' rejected (path traversal)."
        case let .duplicateEntry(path):
            return "Duplicate archive entry '\(path)' rejected."
        case let .crcMismatch(path):
            return "CRC-32 checksum mismatch for '\(path)'."
        case let .ioFailure(reason):
            return "Profile archive I/O failure: \(reason)"
        }
    }
}

/// Pure Swift + `zlib` exporter/importer for secret-free `.omp-profile.zip` archives.
public struct OmpProfileArchiveService: Sendable {
    public static let maxArchiveBytes = 10 * 1024 * 1024          // 10 MiB
    public static let maxTotalUncompressedBytes = 20 * 1024 * 1024 // 20 MiB
    public static let maxEntryCount = 200
    public static let maxSingleFileBytes = 512 * 1024              // 512 KiB

    private static let sensitiveYAMLKeys: Set<String> = [
        "apikey",
        "api_key",
        "token",
        "secret",
        "password",
        "authorization",
        "x-api-key",
        "x-goog-api-key",
        "clientsecret",
        "client_secret",
        "auth.broker.token",
        "access_token",
        "refresh_token",
        "bearer_token",
        "private_key",
    ]

    private static let sensitiveHeaderSubstrings: [String] = [
        "authorization",
        "api-key",
        "apikey",
        "token",
        "secret",
        "password",
        "cookie",
        "x-auth",
    ]

    private static let secretValuePatterns: [(regex: NSRegularExpression, replacement: String)] = {
        let specs: [(String, String)] = [
            (#"sk-[A-Za-z0-9_-]{8,}"#, "[REDACTED]"),
            (#"ghp_[A-Za-z0-9]{10,}"#, "[REDACTED]"),
            (#"github_pat_[A-Za-z0-9_]{10,}"#, "[REDACTED]"),
            (#"glpat-[A-Za-z0-9_-]{10,}"#, "[REDACTED]"),
            (#"AIza[A-Za-z0-9_-]{10,}"#, "[REDACTED]"),
            (#"(?i)Bearer\s+[A-Za-z0-9._\-+/=]{8,}"#, "Bearer [REDACTED]"),
        ]
        return specs.compactMap { pattern, replacement in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, replacement)
        }
    }()

    public init() {}

    // MARK: - Secret Scrubbing

    /// Strips sensitive keys, secret header entries, and secret token patterns from YAML text.
    public static func scrubSecrets(inYAML rawYAML: String) -> (sanitized: String, scrubbedCount: Int) {
        let normalized = rawYAML
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let hadTrailingNewline = normalized.hasSuffix("\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if hadTrailingNewline && lines.last == "" {
            lines.removeLast()
        }

        var output: [String] = []
        var scrubbedCount = 0
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let indent = leadingSpaceWidth(line)
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                output.append(line)
                index += 1
                continue
            }

            if let parsedKey = extractYAMLKey(fromTrimmedLine: trimmed) {
                let normalizedKey = parsedKey.key.lowercased()
                let listPrefix = parsedKey.isListItem ? "- " : ""
                let prefix = String(line.prefix(indent))
                let keyIndent = parsedKey.isListItem ? indent + parsedKey.listKeyOffset : indent

                if sensitiveYAMLKeys.contains(normalizedKey) {
                    scrubbedCount += 1
                    index += 1
                    if parsedKey.inlineValue == nil {
                        while index < lines.count {
                            let nextLine = lines[index]
                            let nextTrimmed = nextLine.trimmingCharacters(in: .whitespaces)
                            if nextTrimmed.isEmpty {
                                index += 1
                                continue
                            }
                            if leadingSpaceWidth(nextLine) > keyIndent {
                                index += 1
                            } else {
                                break
                            }
                        }
                    }
                    if parsedKey.isListItem && hasListItemSibling(lines: lines, from: index, listIndent: indent) {
                        output.append("\(prefix)-")
                    }
                    continue
                }

                if normalizedKey == "headers" {
                    if let inlineVal = parsedKey.inlineValue,
                       inlineVal.hasPrefix("{"),
                       inlineVal.hasSuffix("}")
                    {
                        let (scrubbedInline, count) = scrubFlowValue(inlineVal, insideHeaders: true)
                        scrubbedCount += count
                        if let scrubbedInline {
                            output.append("\(prefix)\(listPrefix)\(parsedKey.rawKeyPrefix): \(scrubbedInline)")
                        } else if parsedKey.isListItem && hasListItemSibling(lines: lines, from: index + 1, listIndent: indent) {
                            output.append("\(prefix)-")
                        }
                        index += 1
                        continue
                    }

                    // Multi-line `headers:` block: filter sensitive child header keys.
                    var keptHeaderLines: [String] = []
                    var childIndex = index + 1
                    var inBlock = false
                    while childIndex < lines.count {
                        let childLine = lines[childIndex]
                        let childTrimmed = childLine.trimmingCharacters(in: .whitespaces)
                        if childTrimmed.isEmpty {
                            childIndex += 1
                            continue
                        }
                        let childIndent = leadingSpaceWidth(childLine)
                        if childIndent <= keyIndent {
                            break
                        }
                        inBlock = true
                        if let childParsed = extractYAMLKey(fromTrimmedLine: childTrimmed),
                           isSensitiveHeaderName(childParsed.key)
                        {
                            scrubbedCount += 1
                            childIndex += 1
                            while childIndex < lines.count {
                                let grandLine = lines[childIndex]
                                let grandTrimmed = grandLine.trimmingCharacters(in: .whitespaces)
                                if grandTrimmed.isEmpty {
                                    childIndex += 1
                                    continue
                                }
                                if leadingSpaceWidth(grandLine) > childIndent {
                                    childIndex += 1
                                } else {
                                    break
                                }
                            }
                        } else {
                            let (scrubbedChild, patternHits) = scrubSecretPatterns(in: childLine)
                            scrubbedCount += patternHits
                            keptHeaderLines.append(scrubbedChild)
                            childIndex += 1
                        }
                    }

                    if inBlock {
                        if !keptHeaderLines.isEmpty {
                            output.append(line)
                            output.append(contentsOf: keptHeaderLines)
                        } else if parsedKey.isListItem && hasListItemSibling(lines: lines, from: childIndex, listIndent: indent) {
                            output.append("\(prefix)-")
                        }
                        index = childIndex
                        continue
                    }
                }

                if let inlineVal = parsedKey.inlineValue,
                   (inlineVal.hasPrefix("{") && inlineVal.hasSuffix("}"))
                   || (inlineVal.hasPrefix("[") && inlineVal.hasSuffix("]"))
                {
                    let (scrubbedFlow, count) = scrubFlowValue(inlineVal, insideHeaders: false)
                    scrubbedCount += count
                    if let scrubbedFlow {
                        output.append("\(prefix)\(listPrefix)\(parsedKey.rawKeyPrefix): \(scrubbedFlow)")
                    } else if parsedKey.isListItem && hasListItemSibling(lines: lines, from: index + 1, listIndent: indent) {
                        output.append("\(prefix)-")
                    }
                    index += 1
                    continue
                }
            }

            let (scrubbedLine, patternHits) = scrubSecretPatterns(in: line)
            scrubbedCount += patternHits
            output.append(scrubbedLine)
            index += 1
        }

        var result = output.joined(separator: "\n")
        if hadTrailingNewline && !result.isEmpty {
            result += "\n"
        }
        return (result, scrubbedCount)
    }

    private static func scrubSecretsInMarkdown(_ rawMarkdown: String) -> (sanitized: String, scrubbedCount: Int) {
        let normalized = rawMarkdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let endIdx = lines.dropFirst().firstIndex(where: {
                  let t = $0.trimmingCharacters(in: .whitespaces)
                  return t == "---" || t == "..."
              })
        else {
            return scrubSecretPatterns(in: normalized)
        }

        let fmRaw = lines[1..<endIdx].joined(separator: "\n") + "\n"
        let (scrubbedFM, fmCount) = scrubSecrets(inYAML: fmRaw)
        let bodyRaw = lines[(endIdx + 1)...].joined(separator: "\n")
        let (scrubbedBody, bodyCount) = scrubSecretPatterns(in: bodyRaw)

        var rebuilt = "---\n"
        rebuilt += scrubbedFM
        if !rebuilt.hasSuffix("\n") { rebuilt += "\n" }
        rebuilt += "---"
        if !scrubbedBody.isEmpty {
            rebuilt += "\n" + scrubbedBody
        } else if normalized.hasSuffix("\n") {
            rebuilt += "\n"
        }
        return (rebuilt, fmCount + bodyCount)
    }

    private static func scrubProfileJSON(_ rawData: Data) throws -> (sanitizedData: Data, scrubbedCount: Int) {
        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: rawData)
        } catch {
            throw OmpProfileArchiveError.invalidArchiveFormat("vibearbor-profile.json is invalid.")
        }
        guard jsonObject is [String: Any] else {
            throw OmpProfileArchiveError.invalidArchiveFormat("vibearbor-profile.json is invalid.")
        }

        var scrubbedCount = 0
        let sanitizedObj = scrubJSONValue(jsonObject, scrubbedCount: &scrubbedCount)

        guard JSONSerialization.isValidJSONObject(sanitizedObj),
              let sanitizedInputData = try? JSONSerialization.data(withJSONObject: sanitizedObj),
              let decoded = try? JSONDecoder().decode(VibeArborOmpProfileExtension.self, from: sanitizedInputData)
        else {
            throw OmpProfileArchiveError.invalidArchiveFormat("vibearbor-profile.json is invalid.")
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let reencoded = try encoder.encode(decoded)
            return (reencoded, scrubbedCount)
        } catch {
            throw OmpProfileArchiveError.invalidArchiveFormat("vibearbor-profile.json is invalid.")
        }
    }

    private static func scrubJSONValue(_ value: Any, scrubbedCount: inout Int) -> Any {
        if let dict = value as? [String: Any] {
            var cleaned: [String: Any] = [:]
            for (key, val) in dict {
                let lower = key.lowercased()
                if sensitiveYAMLKeys.contains(lower) || isSensitiveHeaderName(key) {
                    scrubbedCount += 1
                    continue
                }
                cleaned[key] = scrubJSONValue(val, scrubbedCount: &scrubbedCount)
            }
            return cleaned
        }
        if let array = value as? [Any] {
            return array.map { scrubJSONValue($0, scrubbedCount: &scrubbedCount) }
        }
        if let str = value as? String {
            let (scrubbed, hits) = scrubSecretPatterns(in: str)
            scrubbedCount += hits
            return scrubbed
        }
        return value
    }

    private static func scrubSecretPatterns(in text: String) -> (String, Int) {
        var current = text
        var hits = 0
        for (regex, replacement) in secretValuePatterns {
            let fullRange = NSRange(current.startIndex..<current.endIndex, in: current)
            let matches = regex.numberOfMatches(in: current, options: [], range: fullRange)
            if matches > 0 {
                hits += matches
                current = regex.stringByReplacingMatches(
                    in: current,
                    options: [],
                    range: fullRange,
                    withTemplate: replacement
                )
            }
        }
        return (current, hits)
    }

    private static func hasListItemSibling(lines: [String], from index: Int, listIndent: Int) -> Bool {
        var scan = index
        while scan < lines.count {
            let trimmed = lines[scan].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                scan += 1
                continue
            }
            let nextIndent = leadingSpaceWidth(lines[scan])
            return nextIndent > listIndent && !trimmed.hasPrefix("- ") && trimmed != "-"
        }
        return false
    }

    private static func scrubFlowValue(_ raw: String, insideHeaders: Bool) -> (sanitized: String?, scrubbedCount: Int) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") {
            let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            if inner.isEmpty { return ("{}", 0) }
            guard let parts = try? OmpYAMLCodec.splitTopLevelCommas(inner) else {
                let (fallback, hits) = scrubSecretPatterns(in: trimmed)
                return (fallback, hits)
            }

            var kept: [String] = []
            var totalHits = 0
            for part in parts where !part.isEmpty {
                if let parsed = extractYAMLKey(fromTrimmedLine: part), !parsed.isListItem {
                    let lower = parsed.key.lowercased()
                    if sensitiveYAMLKeys.contains(lower) || (insideHeaders && isSensitiveHeaderName(parsed.key)) {
                        totalHits += 1
                        continue
                    }
                    if let val = parsed.inlineValue {
                        if lower == "headers" {
                            let (sub, subHits) = scrubFlowValue(val, insideHeaders: true)
                            totalHits += subHits
                            if let sub {
                                kept.append("\(parsed.rawKeyPrefix): \(sub)")
                            }
                            continue
                        }
                        if (val.hasPrefix("{") && val.hasSuffix("}")) || (val.hasPrefix("[") && val.hasSuffix("]")) {
                            let (sub, subHits) = scrubFlowValue(val, insideHeaders: false)
                            totalHits += subHits
                            if let sub {
                                kept.append("\(parsed.rawKeyPrefix): \(sub)")
                            }
                            continue
                        }
                        let (scrubbedVal, hits) = scrubSecretPatterns(in: val)
                        totalHits += hits
                        kept.append("\(parsed.rawKeyPrefix): \(scrubbedVal)")
                    } else {
                        kept.append("\(parsed.rawKeyPrefix):")
                    }
                } else {
                    let (scrubbedPart, hits) = scrubSecretPatterns(in: part)
                    totalHits += hits
                    kept.append(scrubbedPart)
                }
            }

            if kept.isEmpty {
                return (nil, totalHits)
            }
            return ("{\(kept.joined(separator: ", "))}", totalHits)
        }

        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            if inner.isEmpty { return ("[]", 0) }
            guard let items = try? OmpYAMLCodec.splitTopLevelCommas(inner) else {
                let (fallback, hits) = scrubSecretPatterns(in: trimmed)
                return (fallback, hits)
            }

            var kept: [String] = []
            var totalHits = 0
            for item in items where !item.isEmpty {
                if (item.hasPrefix("{") && item.hasSuffix("}")) || (item.hasPrefix("[") && item.hasSuffix("]")) {
                    let (sub, subHits) = scrubFlowValue(item, insideHeaders: false)
                    totalHits += subHits
                    if let sub {
                        kept.append(sub)
                    }
                } else {
                    let (scrubbedItem, hits) = scrubSecretPatterns(in: item)
                    totalHits += hits
                    kept.append(scrubbedItem)
                }
            }
            return ("[\(kept.joined(separator: ", "))]", totalHits)
        }

        let (scrubbed, hits) = scrubSecretPatterns(in: trimmed)
        return (scrubbed, hits)
    }

    private static func isSensitiveHeaderName(_ rawKey: String) -> Bool {
        let lower = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if sensitiveYAMLKeys.contains(lower) {
            return true
        }
        return sensitiveHeaderSubstrings.contains { lower.contains($0) }
    }

    private static func extractYAMLKey(
        fromTrimmedLine trimmed: String
    ) -> (key: String, rawKeyPrefix: String, inlineValue: String?, isListItem: Bool, listKeyOffset: Int)? {
        guard !trimmed.isEmpty, trimmed != "-" else { return nil }

        var isListItem = false
        var listKeyOffset = 0
        var target = trimmed
        if trimmed.hasPrefix("- ") {
            isListItem = true
            let afterDash = trimmed.dropFirst(2)
            let stripped = afterDash.drop(while: { $0 == " " || $0 == "\t" })
            listKeyOffset = 2 + (afterDash.count - stripped.count)
            target = String(stripped)
            guard !target.isEmpty else { return nil }
        }

        if target.hasPrefix("\"") || target.hasPrefix("'") {
            let quote = target.first!
            var idx = target.index(after: target.startIndex)
            var key = ""
            while idx < target.endIndex {
                let ch = target[idx]
                if ch == "\\" && quote == "\"" {
                    let next = target.index(after: idx)
                    guard next < target.endIndex else { return nil }
                    key.append(target[next])
                    idx = target.index(after: next)
                    continue
                }
                if ch == quote {
                    let afterQuote = target.index(after: idx)
                    let rawPrefix = String(target[..<afterQuote])
                    let rest = target[afterQuote...].trimmingCharacters(in: .whitespaces)
                    guard rest.hasPrefix(":") else { return nil }
                    let val = rest.dropFirst().trimmingCharacters(in: .whitespaces)
                    return (key, rawPrefix, val.isEmpty ? nil : String(val), isListItem, listKeyOffset)
                }
                key.append(ch)
                idx = target.index(after: idx)
            }
            return nil
        }

        var idx = target.startIndex
        while idx < target.endIndex {
            if target[idx] == ":" {
                let next = target.index(after: idx)
                if next == target.endIndex {
                    let key = String(target[..<idx]).trimmingCharacters(in: .whitespaces)
                    return key.isEmpty ? nil : (key, key, nil, isListItem, listKeyOffset)
                }
                if target[next] == " " || target[next] == "\t" {
                    let key = String(target[..<idx]).trimmingCharacters(in: .whitespaces)
                    let val = String(target[next...]).trimmingCharacters(in: .whitespaces)
                    return key.isEmpty ? nil : (key, key, val.isEmpty ? nil : val, isListItem, listKeyOffset)
                }
            }
            idx = target.index(after: idx)
        }
        return nil
    }

    private static func leadingSpaceWidth(_ line: String) -> Int {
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

    // MARK: - Export

    /// Exports secret-scrubbed OMP configuration files into a `.omp-profile.zip` archive (Store Method 0).
    public func exportProfileArchive(
        from store: OmpConfigurationStore,
        outputDirectory: URL? = nil
    ) throws -> (url: URL, preview: OmpProfileArchivePreview) {
        let rawFiles = try store.loadRawConfigFiles()
        var archiveEntries: [(path: String, data: Data)] = []
        var totalScrubbed = 0
        var agentCount = 0
        var skillCount = 0
        var promptCount = 0
        var hasConfigYml = false
        var hasModelsYml = false
        var hasVibeArborProfile = false

        for relPath in rawFiles.keys.sorted() {
            guard let rawText = rawFiles[relPath] else { continue }
            let sanitizedData: Data

            if relPath == "config.yml" {
                hasConfigYml = true
                let (sanitized, count) = Self.scrubSecrets(inYAML: rawText)
                totalScrubbed += count
                sanitizedData = Data(sanitized.utf8)
            } else if relPath == "models.yml" {
                hasModelsYml = true
                let (sanitized, count) = Self.scrubSecrets(inYAML: rawText)
                totalScrubbed += count
                sanitizedData = Data(sanitized.utf8)
            } else if relPath == "vibearbor-profile.json" {
                hasVibeArborProfile = true
                let (data, count) = try Self.scrubProfileJSON(Data(rawText.utf8))
                totalScrubbed += count
                sanitizedData = data
            } else if relPath.hasPrefix("agents/") {
                agentCount += 1
                let (sanitized, count) = Self.scrubSecretsInMarkdown(rawText)
                totalScrubbed += count
                sanitizedData = Data(sanitized.utf8)
            } else if relPath.hasPrefix("skills/") {
                skillCount += 1
                let (sanitized, count) = Self.scrubSecretsInMarkdown(rawText)
                totalScrubbed += count
                sanitizedData = Data(sanitized.utf8)
            } else if relPath.hasPrefix("prompts/") {
                promptCount += 1
                let (sanitized, count) = Self.scrubSecretsInMarkdown(rawText)
                totalScrubbed += count
                sanitizedData = Data(sanitized.utf8)
            } else {
                continue
            }

            guard sanitizedData.count <= Self.maxSingleFileBytes else {
                throw OmpProfileArchiveError.entryTooLarge(
                    path: relPath,
                    bytes: sanitizedData.count,
                    limit: Self.maxSingleFileBytes
                )
            }
            archiveEntries.append((relPath, sanitizedData))
        }

        let exportedPaths = archiveEntries.map(\.path)
        let manifestObj: [String: Any] = [
            "formatVersion": 1,
            "exportedAt": ISO8601DateFormatter().string(from: Date()),
            "scrubbedSecretsCount": totalScrubbed,
            "files": exportedPaths,
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifestObj, options: [.prettyPrinted, .sortedKeys])
        archiveEntries.append(("manifest.json", manifestData))

        let totalBytes = archiveEntries.reduce(0) { $0 + $1.data.count }
        guard archiveEntries.count <= Self.maxEntryCount else {
            throw OmpProfileArchiveError.tooManyEntries(count: archiveEntries.count, limit: Self.maxEntryCount)
        }
        guard totalBytes <= Self.maxTotalUncompressedBytes else {
            throw OmpProfileArchiveError.totalUncompressedTooLarge(
                bytes: totalBytes,
                limit: Self.maxTotalUncompressedBytes
            )
        }

        let fileManager = FileManager.default
        let destDir = (outputDirectory ?? fileManager.temporaryDirectory).standardizedFileURL
        try fileManager.createDirectory(at: destDir, withIntermediateDirectories: true)

        let archiveURL = destDir.appendingPathComponent(
            "vibearbor-profile-\(Self.timestampSlug()).omp-profile.zip",
            isDirectory: false
        )
        let zipData = try Self.buildStoreZIP(entries: archiveEntries)
        guard zipData.count <= Self.maxArchiveBytes else {
            throw OmpProfileArchiveError.archiveTooLarge(bytes: zipData.count, limit: Self.maxArchiveBytes)
        }
        try zipData.write(to: archiveURL, options: .atomic)

        let preview = OmpProfileArchivePreview(
            filePaths: exportedPaths,
            agentCount: agentCount,
            skillCount: skillCount,
            promptCount: promptCount,
            hasConfigYml: hasConfigYml,
            hasModelsYml: hasModelsYml,
            hasVibeArborProfile: hasVibeArborProfile,
            scrubbedSecretsCount: totalScrubbed,
            totalUncompressedBytes: totalBytes,
            warnings: []
        )
        return (archiveURL, preview)
    }

    // MARK: - Preview & Import

    /// Inspects and validates a `.omp-profile.zip` archive (Store or Deflate) without mutating disk state.
    public func previewProfileArchive(archiveURL: URL) throws -> OmpProfileArchivePreview {
        let parsed = try parseAndValidateArchive(archiveURL: archiveURL)
        return parsed.preview
    }

    /// Validates, scrubs, and atomically imports a `.omp-profile.zip` archive into `store`.
    @discardableResult
    public func importProfileArchive(
        archiveURL: URL,
        into store: OmpConfigurationStore
    ) throws -> OmpProfileArchivePreview {
        let parsed = try parseAndValidateArchive(archiveURL: archiveURL)
        guard !parsed.sanitizedEntries.isEmpty else {
            throw OmpProfileArchiveError.invalidArchiveFormat(
                "Profile archive contains no supported configuration files."
            )
        }
        let fileManager = FileManager.default

        return try store.performLocked {
            let agentDir = try store.ensureAgentDirectory()
            let parentDir = agentDir.deletingLastPathComponent()
            let token = UUID().uuidString
            let stagingDir = parentDir.appendingPathComponent(".agent-staging-\(token)", isDirectory: true)
            let backupDir = parentDir.appendingPathComponent(".agent-backup-\(token)", isDirectory: true)

            defer {
                try? fileManager.removeItem(at: stagingDir)
            }

            do {
                try fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                for (relPath, data) in parsed.sanitizedEntries {
                    let target = stagingDir.appendingPathComponent(relPath, isDirectory: false)
                    try fileManager.createDirectory(
                        at: target.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try data.write(to: target, options: .atomic)
                }
            } catch {
                throw OmpProfileArchiveError.ioFailure("Failed staging imported profile: \(error.localizedDescription)")
            }

            let managedItems = [
                "config.yml",
                "models.yml",
                "vibearbor-profile.json",
                "agents",
                "skills",
                "prompts",
            ]

            // Atomic swap of managed profile items with rollback on any error.
            try fileManager.createDirectory(at: backupDir, withIntermediateDirectories: true)
            var backedUpItems: [String] = []

            do {
                for item in managedItems {
                    let existing = agentDir.appendingPathComponent(item, isDirectory: false)
                    var st = stat()
                    if lstat(existing.path, &st) == 0 {
                        let backupTarget = backupDir.appendingPathComponent(item, isDirectory: false)
                        try fileManager.moveItem(at: existing, to: backupTarget)
                        backedUpItems.append(item)
                    }
                }

                for item in managedItems {
                    let staged = stagingDir.appendingPathComponent(item, isDirectory: false)
                    if fileManager.fileExists(atPath: staged.path) {
                        let dest = agentDir.appendingPathComponent(item, isDirectory: false)
                        try fileManager.moveItem(at: staged, to: dest)
                    }
                }

                try? fileManager.removeItem(at: backupDir)
            } catch {
                // Rollback any moved staged items and restore backed-up profile items.
                for item in managedItems {
                    let dest = agentDir.appendingPathComponent(item, isDirectory: false)
                    if fileManager.fileExists(atPath: dest.path) {
                        try? fileManager.removeItem(at: dest)
                    }
                }
                for item in backedUpItems {
                    let backupTarget = backupDir.appendingPathComponent(item, isDirectory: false)
                    let original = agentDir.appendingPathComponent(item, isDirectory: false)
                    if fileManager.fileExists(atPath: backupTarget.path) {
                        try? fileManager.moveItem(at: backupTarget, to: original)
                    }
                }
                try? fileManager.removeItem(at: backupDir)
                throw OmpProfileArchiveError.ioFailure("Failed applying imported profile: \(error.localizedDescription)")
            }

            return parsed.preview
        }
    }

    // MARK: - Archive Parsing & Validation

    private struct ParsedArchive {
        let sanitizedEntries: [(path: String, data: Data)]
        let preview: OmpProfileArchivePreview
    }

    private func parseAndValidateArchive(archiveURL: URL) throws -> ParsedArchive {
        let standardized = archiveURL.standardizedFileURL
        var st = stat()
        guard lstat(standardized.path, &st) == 0 else {
            throw OmpProfileArchiveError.archiveNotFound(standardized.path)
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw OmpProfileArchiveError.symlinkEntryRejected(standardized.path)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw OmpProfileArchiveError.invalidArchiveFormat("Archive path is not a regular file.")
        }
        let fileSize = st.st_size >= 0 ? Int(st.st_size) : 0
        guard fileSize <= Self.maxArchiveBytes else {
            throw OmpProfileArchiveError.archiveTooLarge(bytes: fileSize, limit: Self.maxArchiveBytes)
        }

        let archiveData: Data
        do {
            archiveData = try Data(contentsOf: standardized)
        } catch {
            throw OmpProfileArchiveError.ioFailure("Unable to read archive: \(error.localizedDescription)")
        }
        guard archiveData.count <= Self.maxArchiveBytes else {
            throw OmpProfileArchiveError.archiveTooLarge(bytes: archiveData.count, limit: Self.maxArchiveBytes)
        }

        let rawEntries = try Self.readZIPEntries(from: archiveData)

        var seenNormalized = Set<String>()
        var sanitizedEntries: [(path: String, data: Data)] = []
        var warnings: [String] = []
        var scrubbedSecretsCount = 0
        var totalUncompressedBytes = 0
        var agentCount = 0
        var skillCount = 0
        var promptCount = 0
        var hasConfigYml = false
        var hasModelsYml = false
        var hasVibeArborProfile = false

        for entry in rawEntries {
            let normalized = Self.stripSupportedArchivePrefix(entry.path)
            if normalized.isEmpty {
                continue
            }
            if !seenNormalized.insert(normalized).inserted {
                throw OmpProfileArchiveError.duplicateEntry(normalized)
            }

            if normalized == "manifest.json" {
                continue
            }

            guard let kind = Self.classifyAllowlistedPath(normalized) else {
                warnings.append("Skipped disallowed entry '\(normalized)'.")
                continue
            }

            totalUncompressedBytes += entry.data.count
            guard totalUncompressedBytes <= Self.maxTotalUncompressedBytes else {
                throw OmpProfileArchiveError.totalUncompressedTooLarge(
                    bytes: totalUncompressedBytes,
                    limit: Self.maxTotalUncompressedBytes
                )
            }

            switch kind {
            case .configYml:
                hasConfigYml = true
                guard let text = String(data: entry.data, encoding: .utf8) else {
                    throw OmpProfileArchiveError.invalidArchiveFormat("config.yml is not valid UTF-8.")
                }
                let (sanitized, count) = Self.scrubSecrets(inYAML: text)
                scrubbedSecretsCount += count
                sanitizedEntries.append((normalized, Data(sanitized.utf8)))

            case .modelsYml:
                hasModelsYml = true
                guard let text = String(data: entry.data, encoding: .utf8) else {
                    throw OmpProfileArchiveError.invalidArchiveFormat("models.yml is not valid UTF-8.")
                }
                let (sanitized, count) = Self.scrubSecrets(inYAML: text)
                scrubbedSecretsCount += count
                sanitizedEntries.append((normalized, Data(sanitized.utf8)))

            case .vibeArborProfile:
                hasVibeArborProfile = true
                let (sanitizedData, count) = try Self.scrubProfileJSON(entry.data)
                scrubbedSecretsCount += count
                sanitizedEntries.append((normalized, sanitizedData))

            case .agent:
                agentCount += 1
                guard let text = String(data: entry.data, encoding: .utf8) else {
                    throw OmpProfileArchiveError.invalidArchiveFormat("'\(normalized)' is not valid UTF-8.")
                }
                let (sanitized, count) = Self.scrubSecretsInMarkdown(text)
                scrubbedSecretsCount += count
                sanitizedEntries.append((normalized, Data(sanitized.utf8)))

            case .skill:
                skillCount += 1
                guard let text = String(data: entry.data, encoding: .utf8) else {
                    throw OmpProfileArchiveError.invalidArchiveFormat("'\(normalized)' is not valid UTF-8.")
                }
                let (sanitized, count) = Self.scrubSecretsInMarkdown(text)
                scrubbedSecretsCount += count
                sanitizedEntries.append((normalized, Data(sanitized.utf8)))

            case .prompt:
                promptCount += 1
                guard let text = String(data: entry.data, encoding: .utf8) else {
                    throw OmpProfileArchiveError.invalidArchiveFormat("'\(normalized)' is not valid UTF-8.")
                }
                let (sanitized, count) = Self.scrubSecretsInMarkdown(text)
                scrubbedSecretsCount += count
                sanitizedEntries.append((normalized, Data(sanitized.utf8)))
            }
        }

        let filePaths = sanitizedEntries.map(\.path).sorted()
        let preview = OmpProfileArchivePreview(
            filePaths: filePaths,
            agentCount: agentCount,
            skillCount: skillCount,
            promptCount: promptCount,
            hasConfigYml: hasConfigYml,
            hasModelsYml: hasModelsYml,
            hasVibeArborProfile: hasVibeArborProfile,
            scrubbedSecretsCount: scrubbedSecretsCount,
            totalUncompressedBytes: totalUncompressedBytes,
            warnings: warnings
        )
        return ParsedArchive(sanitizedEntries: sanitizedEntries, preview: preview)
    }

    private enum AllowlistedEntryKind {
        case configYml
        case modelsYml
        case vibeArborProfile
        case agent
        case skill
        case prompt
    }

    private static func classifyAllowlistedPath(_ normalizedPath: String) -> AllowlistedEntryKind? {
        switch normalizedPath {
        case "config.yml":
            return .configYml
        case "models.yml":
            return .modelsYml
        case "vibearbor-profile.json":
            return .vibeArborProfile
        default:
            break
        }

        let components = normalizedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if components.count == 2 && components[0] == "agents" && components[1].hasSuffix(".md") {
            let slug = String(components[1].dropLast(3))
            if (try? OmpConfigurationStore.validateAgentSlug(slug)) != nil {
                return .agent
            }
            return nil
        }

        if components.count == 3 && components[0] == "skills" && components[2] == "SKILL.md" {
            if (try? OmpConfigurationStore.validateSlug(components[1])) != nil {
                return .skill
            }
            return nil
        }

        if components.count == 2 && components[0] == "skills" && components[1].hasSuffix(".md") {
            let slug = String(components[1].dropLast(3))
            if (try? OmpConfigurationStore.validateSlug(slug)) != nil {
                return .skill
            }
            return nil
        }

        if components.count == 2 && components[0] == "prompts" && components[1].hasSuffix(".md") {
            let slug = String(components[1].dropLast(3))
            if (try? OmpConfigurationStore.validateSlug(slug)) != nil {
                return .prompt
            }
            return nil
        }

        return nil
    }

    private static func stripSupportedArchivePrefix(_ path: String) -> String {
        var current = path
        while current.hasPrefix("./") {
            current = String(current.dropFirst(2))
        }
        if current.hasPrefix(".omp/agent/") {
            current = String(current.dropFirst(".omp/agent/".count))
        } else if current.hasPrefix("agent/") {
            current = String(current.dropFirst("agent/".count))
        }
        return current
    }

    private static func validateRawZIPEntryPath(_ rawPath: String) throws {
        guard !rawPath.isEmpty,
              !rawPath.hasPrefix("/"),
              !rawPath.contains("\\"),
              !rawPath.contains("\0")
        else {
            throw OmpProfileArchiveError.zipSlipRejected(rawPath)
        }
        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        if segments.contains("..") {
            throw OmpProfileArchiveError.zipSlipRejected(rawPath)
        }
    }

    // MARK: - Pure Swift + zlib ZIP Reader (Store Method 0 & Deflate Method 8)

    private struct RawZIPEntry {
        let path: String
        let data: Data
    }

    private static func readZIPEntries(from data: Data) throws -> [RawZIPEntry] {
        guard data.count >= 22 else {
            throw OmpProfileArchiveError.invalidArchiveFormat("File is too small to be a ZIP archive.")
        }

        let minEOCDOffset = max(0, data.count - 22 - 65_535)
        var eocdOffset: Int?
        var scan = data.count - 22
        while scan >= minEOCDOffset {
            if readLE32(data, at: scan) == 0x0605_4B50 {
                let commentLen = Int(readLE16(data, at: scan + 20))
                if scan + 22 + commentLen == data.count {
                    eocdOffset = scan
                    break
                }
            }
            if scan == 0 { break }
            scan -= 1
        }

        guard let eocd = eocdOffset else {
            throw OmpProfileArchiveError.invalidArchiveFormat("Missing End of Central Directory record.")
        }

        let diskNumber = readLE16(data, at: eocd + 4)
        let cdDisk = readLE16(data, at: eocd + 6)
        let entriesOnDisk = Int(readLE16(data, at: eocd + 8))
        let totalEntries = Int(readLE16(data, at: eocd + 10))
        let cdSize = Int(readLE32(data, at: eocd + 12))
        let cdOffset = Int(readLE32(data, at: eocd + 16))

        guard diskNumber == 0 && cdDisk == 0 && entriesOnDisk == totalEntries else {
            throw OmpProfileArchiveError.invalidArchiveFormat("Multi-disk ZIP archives are not supported.")
        }
        guard totalEntries <= maxEntryCount else {
            throw OmpProfileArchiveError.tooManyEntries(count: totalEntries, limit: maxEntryCount)
        }
        guard cdOffset >= 0, cdSize >= 0, cdOffset + cdSize <= eocd else {
            throw OmpProfileArchiveError.invalidArchiveFormat("Central Directory range is out of bounds.")
        }

        var entries: [RawZIPEntry] = []
        entries.reserveCapacity(totalEntries)
        var cursor = cdOffset
        var cumulativeUncompressed = 0

        for _ in 0..<totalEntries {
            guard cursor + 46 <= cdOffset + cdSize,
                  readLE32(data, at: cursor) == 0x0201_4B50
            else {
                throw OmpProfileArchiveError.invalidArchiveFormat("Corrupted Central Directory header.")
            }

            let flags = readLE16(data, at: cursor + 8)
            let method = readLE16(data, at: cursor + 10)
            let expectedCRC = readLE32(data, at: cursor + 16)
            let compressedSize = Int(readLE32(data, at: cursor + 20))
            let uncompressedSize = Int(readLE32(data, at: cursor + 24))
            let fileNameLen = Int(readLE16(data, at: cursor + 28))
            let extraLen = Int(readLE16(data, at: cursor + 30))
            let commentLen = Int(readLE16(data, at: cursor + 32))
            let externalAttr = readLE32(data, at: cursor + 38)
            let localOffset = Int(readLE32(data, at: cursor + 42))

            let nameStart = cursor + 46
            let nextRecord = nameStart + fileNameLen + extraLen + commentLen
            guard nextRecord <= cdOffset + cdSize else {
                throw OmpProfileArchiveError.invalidArchiveFormat("Central Directory entry exceeds bounds.")
            }

            let nameData = data[nameStart..<(nameStart + fileNameLen)]
            guard let rawName = String(data: nameData, encoding: .utf8) else {
                throw OmpProfileArchiveError.invalidArchiveFormat("Archive entry filename is not valid UTF-8.")
            }
            try validateRawZIPEntryPath(rawName)

            let posixType = (externalAttr >> 16) & UInt32(S_IFMT)
            if posixType == UInt32(S_IFLNK) {
                throw OmpProfileArchiveError.symlinkEntryRejected(rawName)
            }
            if (flags & 0x0001) != 0 {
                throw OmpProfileArchiveError.encryptedEntryRejected(rawName)
            }

            cursor = nextRecord

            let isDirectory = rawName.hasSuffix("/") || posixType == UInt32(S_IFDIR)
            if isDirectory {
                continue
            }

            guard method == 0 || method == 8 else {
                throw OmpProfileArchiveError.unsupportedCompressionMethod(path: rawName, method: method)
            }
            guard uncompressedSize <= maxSingleFileBytes else {
                throw OmpProfileArchiveError.entryTooLarge(
                    path: rawName,
                    bytes: uncompressedSize,
                    limit: maxSingleFileBytes
                )
            }

            // Parse Local File Header and cross-check against Central Directory metadata.
            guard localOffset >= 0,
                  localOffset + 30 <= cdOffset,
                  readLE32(data, at: localOffset) == 0x0403_4B50
            else {
                throw OmpProfileArchiveError.invalidArchiveFormat("Invalid Local File Header for '\(rawName)'.")
            }

            let localFlags = readLE16(data, at: localOffset + 6)
            let localMethod = readLE16(data, at: localOffset + 8)
            let localCRC = readLE32(data, at: localOffset + 14)
            let localCompressedSize = Int(readLE32(data, at: localOffset + 18))
            let localUncompressedSize = Int(readLE32(data, at: localOffset + 22))
            let localNameLen = Int(readLE16(data, at: localOffset + 26))
            let localExtraLen = Int(readLE16(data, at: localOffset + 28))
            let payloadStart = localOffset + 30 + localNameLen + localExtraLen
            guard payloadStart >= localOffset + 30, payloadStart <= cdOffset else {
                throw OmpProfileArchiveError.invalidArchiveFormat("Local File Header exceeds bounds for '\(rawName)'.")
            }

            if (localFlags & 0x0001) != 0 {
                throw OmpProfileArchiveError.encryptedEntryRejected(rawName)
            }
            guard localMethod == method else {
                throw OmpProfileArchiveError.invalidArchiveFormat("Local/Central compression method mismatch for '\(rawName)'.")
            }
            let localNameData = data[(localOffset + 30)..<(localOffset + 30 + localNameLen)]
            guard localNameData == nameData else {
                throw OmpProfileArchiveError.invalidArchiveFormat("Local/Central filename mismatch for '\(rawName)'.")
            }
            if (flags & 0x0008) == 0 && (localFlags & 0x0008) == 0 {
                guard localCRC == expectedCRC,
                      localCompressedSize == compressedSize,
                      localUncompressedSize == uncompressedSize
                else {
                    throw OmpProfileArchiveError.invalidArchiveFormat("Local/Central header metadata mismatch for '\(rawName)'.")
                }
            }

            let payloadEnd = payloadStart + compressedSize
            guard payloadEnd <= cdOffset else {
                throw OmpProfileArchiveError.invalidArchiveFormat("Compressed payload out of bounds for '\(rawName)'.")
            }

            let compressedSlice = data[payloadStart..<payloadEnd]
            let decompressed: Data
            if method == 0 {
                guard compressedSlice.count == uncompressedSize else {
                    throw OmpProfileArchiveError.invalidArchiveFormat("Stored entry size mismatch for '\(rawName)'.")
                }
                guard compressedSlice.count <= maxSingleFileBytes else {
                    throw OmpProfileArchiveError.entryTooLarge(
                        path: rawName,
                        bytes: compressedSlice.count,
                        limit: maxSingleFileBytes
                    )
                }
                decompressed = Data(compressedSlice)
            } else {
                decompressed = try inflateRawDeflate(
                    compressedSlice,
                    entryPath: rawName,
                    maxEntryBytes: maxSingleFileBytes,
                    remainingBudget: maxTotalUncompressedBytes - cumulativeUncompressed
                )
                guard decompressed.count == uncompressedSize else {
                    throw OmpProfileArchiveError.invalidArchiveFormat("Deflate uncompressed size mismatch for '\(rawName)'.")
                }
            }

            cumulativeUncompressed += decompressed.count
            guard cumulativeUncompressed <= maxTotalUncompressedBytes else {
                throw OmpProfileArchiveError.totalUncompressedTooLarge(
                    bytes: cumulativeUncompressed,
                    limit: maxTotalUncompressedBytes
                )
            }

            let actualCRC = computeCRC32(decompressed)
            guard actualCRC == expectedCRC else {
                throw OmpProfileArchiveError.crcMismatch(path: rawName)
            }

            entries.append(RawZIPEntry(path: rawName, data: decompressed))
        }

        return entries
    }

    private static func inflateRawDeflate(
        _ compressed: Data.SubSequence,
        entryPath: String,
        maxEntryBytes: Int,
        remainingBudget: Int
    ) throws -> Data {
        if compressed.isEmpty {
            return Data()
        }

        var stream = z_stream()
        let initStatus = zlib.inflateInit2_(
            &stream,
            -MAX_WBITS,
            zlib.zlibVersion(),
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw OmpProfileArchiveError.invalidArchiveFormat("zlib inflateInit2 failed (\(initStatus)).")
        }
        defer {
            zlib.inflateEnd(&stream)
        }

        var output = Data()
        let chunkSize = 16_384
        var outBuffer = [UInt8](repeating: 0, count: chunkSize)

        let inflateError: OmpProfileArchiveError? = compressed.withUnsafeBytes { rawInput in
            guard let basePtr = rawInput.bindMemory(to: Bytef.self).baseAddress else {
                return .invalidArchiveFormat("Empty compressed buffer for '\(entryPath)'.")
            }
            stream.next_in = UnsafeMutablePointer(mutating: basePtr)
            stream.avail_in = uInt(compressed.count)

            while true {
                let status: Int32 = outBuffer.withUnsafeMutableBytes { rawOut in
                    let outPtr = rawOut.bindMemory(to: Bytef.self).baseAddress!
                    stream.next_out = outPtr
                    stream.avail_out = uInt(chunkSize)
                    return zlib.inflate(&stream, Z_NO_FLUSH)
                }

                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    let nextSize = output.count + produced
                    if nextSize > maxEntryBytes {
                        return .entryTooLarge(path: entryPath, bytes: nextSize, limit: maxEntryBytes)
                    }
                    if nextSize > remainingBudget {
                        return .totalUncompressedTooLarge(
                            bytes: maxTotalUncompressedBytes - remainingBudget + nextSize,
                            limit: maxTotalUncompressedBytes
                        )
                    }
                    output.append(outBuffer, count: produced)
                }

                if status == Z_STREAM_END {
                    return nil
                }
                if status != Z_OK {
                    return .invalidArchiveFormat("Deflate stream failed for '\(entryPath)' (zlib status \(status)).")
                }
                if stream.avail_in == 0 && produced == 0 {
                    return .invalidArchiveFormat("Truncated deflate stream for '\(entryPath)'.")
                }
            }
        }

        if let inflateError {
            throw inflateError
        }
        return output
    }

    // MARK: - Store ZIP Writer (Method 0)

    private struct CentralRecord {
        let nameData: Data
        let dosTime: UInt16
        let dosDate: UInt16
        let crc32: UInt32
        let size: UInt32
        let localOffset: UInt32
    }

    private static func buildStoreZIP(entries: [(path: String, data: Data)]) throws -> Data {
        var zip = Data()
        var records: [CentralRecord] = []
        records.reserveCapacity(entries.count)

        let (dosTime, dosDate) = dosTimestamp(from: Date())

        for (path, payload) in entries {
            let nameData = Data(path.utf8)
            guard nameData.count <= Int(UInt16.max) else {
                throw OmpProfileArchiveError.invalidArchiveFormat("Filename too long: \(path)")
            }
            guard payload.count <= Int(UInt32.max), zip.count <= Int(UInt32.max) else {
                throw OmpProfileArchiveError.archiveTooLarge(bytes: zip.count, limit: maxArchiveBytes)
            }

            let localOffset = UInt32(zip.count)
            let crc = computeCRC32(payload)
            let size32 = UInt32(payload.count)

            appendLE(UInt32(0x0403_4B50), to: &zip)
            appendLE(UInt16(20), to: &zip)
            appendLE(UInt16(0x0800), to: &zip) // UTF-8
            appendLE(UInt16(0), to: &zip)      // Store
            appendLE(dosTime, to: &zip)
            appendLE(dosDate, to: &zip)
            appendLE(crc, to: &zip)
            appendLE(size32, to: &zip)
            appendLE(size32, to: &zip)
            appendLE(UInt16(nameData.count), to: &zip)
            appendLE(UInt16(0), to: &zip)
            zip.append(nameData)
            zip.append(payload)

            records.append(
                CentralRecord(
                    nameData: nameData,
                    dosTime: dosTime,
                    dosDate: dosDate,
                    crc32: crc,
                    size: size32,
                    localOffset: localOffset
                )
            )
        }

        let cdOffset = UInt32(zip.count)
        var cdSize: UInt32 = 0
        let posixFileMode = UInt32(S_IFREG | 0o644) << 16

        for rec in records {
            let before = zip.count
            appendLE(UInt32(0x0201_4B50), to: &zip)
            appendLE(UInt16(0x0314), to: &zip)
            appendLE(UInt16(20), to: &zip)
            appendLE(UInt16(0x0800), to: &zip)
            appendLE(UInt16(0), to: &zip)
            appendLE(rec.dosTime, to: &zip)
            appendLE(rec.dosDate, to: &zip)
            appendLE(rec.crc32, to: &zip)
            appendLE(rec.size, to: &zip)
            appendLE(rec.size, to: &zip)
            appendLE(UInt16(rec.nameData.count), to: &zip)
            appendLE(UInt16(0), to: &zip)
            appendLE(UInt16(0), to: &zip)
            appendLE(UInt16(0), to: &zip)
            appendLE(UInt16(0), to: &zip)
            appendLE(posixFileMode, to: &zip)
            appendLE(rec.localOffset, to: &zip)
            zip.append(rec.nameData)
            cdSize += UInt32(zip.count - before)
        }

        let count16 = UInt16(records.count)
        appendLE(UInt32(0x0605_4B50), to: &zip)
        appendLE(UInt16(0), to: &zip)
        appendLE(UInt16(0), to: &zip)
        appendLE(count16, to: &zip)
        appendLE(count16, to: &zip)
        appendLE(cdSize, to: &zip)
        appendLE(cdOffset, to: &zip)
        appendLE(UInt16(0), to: &zip)

        return zip
    }

    // MARK: - Binary & Timestamp Utilities

    private static func computeCRC32(_ data: Data) -> UInt32 {
        guard !data.isEmpty else {
            return UInt32(zlib.crc32(0, nil, 0) & 0xFFFF_FFFF)
        }
        let crc = data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self).baseAddress
            return zlib.crc32(0, ptr, zlib.uInt(data.count))
        }
        return UInt32(crc & 0xFFFF_FFFF)
    }

    private static func readLE16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readLE32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func dosTimestamp(from date: Date) -> (time: UInt16, date: UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)

        let year = max(1980, min(2107, components.year ?? 1980))
        let month = max(1, min(12, components.month ?? 1))
        let day = max(1, min(31, components.day ?? 1))
        let hour = max(0, min(23, components.hour ?? 0))
        let minute = max(0, min(59, components.minute ?? 0))
        let second = max(0, min(59, components.second ?? 0))

        let dosTime = UInt16((hour << 11) | (minute << 5) | (second / 2))
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }

    private static func timestampSlug() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withYear, .withMonth, .withDay, .withTime]
        let stamp = formatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
        return "\(stamp)-\(UUID().uuidString.prefix(6))"
    }
}
