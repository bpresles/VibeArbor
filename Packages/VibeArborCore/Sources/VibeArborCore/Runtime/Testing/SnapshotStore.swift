import Foundation
import VibeArborContracts

/// Outcome of matching a single snapshot assertion.
public enum SnapshotMatchOutcome: Sendable, Equatable {
    case matched
    case created
    case updated
    case mismatched(expected: String, actual: String)
    case error(String)
}

/// Summary counters for snapshots across a test run.
public struct SnapshotRunSummary: Sendable, Equatable {
    public var matched: Int = 0
    public var created: Int = 0
    public var updated: Int = 0
    public var failed: Int = 0

    public init(matched: Int = 0, created: Int = 0, updated: Int = 0, failed: Int = 0) {
        self.matched = matched
        self.created = created
        self.updated = updated
        self.failed = failed
    }
}

/// Thread-safe Jest/Vitest `.snap` v1 reader/writer and inline snapshot handler,
/// strictly confined to `SandboxPolicy` with per-file locks and atomic writes.
public final class SnapshotStore: @unchecked Sendable {
    private let sandbox: SandboxPolicy
    private let cwd: String
    private let registryLock = NSLock()
    private var fileLocks: [String: NSLock] = [:]
    private var loadedSnapshots: [String: [String: String]] = [:]
    private var dirtyFiles: Set<String> = []
    private var summary = SnapshotRunSummary()

    public init(sandbox: SandboxPolicy, cwd: String) {
        self.sandbox = sandbox
        self.cwd = cwd
    }

    /// Computes and sandbox-validates `__snapshots__/<filename>.snap` for a test file.
    public func snapshotFilePath(for testFilePath: String) -> Result<String, SandboxError> {
        let safeTestPath: String
        switch sandbox.resolvePath(testFilePath, relativeTo: cwd) {
        case let .success(p):
            safeTestPath = p
        case let .failure(err):
            return .failure(err)
        }
        let dir = (safeTestPath as NSString).deletingLastPathComponent
        let file = (safeTestPath as NSString).lastPathComponent
        let snapRel = ((dir as NSString).appendingPathComponent("__snapshots__") as NSString)
            .appendingPathComponent("\(file).snap")
        return sandbox.resolvePath(snapRel, relativeTo: cwd)
    }

    /// Matches or updates a `.snap` v1 entry (`exports[\`key\`] = \`value\`;`).
    public func matchSnapshot(
        testFile: String,
        key: String,
        actualFormatted: String,
        updateSnapshots: Bool
    ) -> SnapshotMatchOutcome {
        let snapPath: String
        switch snapshotFilePath(for: testFile) {
        case let .success(p):
            snapPath = p
        case let .failure(err):
            recordSummary(.error(err.localizedDescription))
            return .error(err.localizedDescription)
        }

        let lock = lockForFile(snapPath)
        return lock.withLock {
            var entries: [String: String]
            if let cached = registryLock.withLock({ loadedSnapshots[snapPath] }) {
                entries = cached
            } else {
                entries = Self.readSnapshotFile(at: snapPath)
                registryLock.withLock {
                    loadedSnapshots[snapPath] = entries
                }
            }

            if let existing = entries[key] {
                if existing == actualFormatted {
                    recordSummary(.matched)
                    return .matched
                }
                if updateSnapshots {
                    entries[key] = actualFormatted
                    registryLock.withLock {
                        loadedSnapshots[snapPath] = entries
                        dirtyFiles.insert(snapPath)
                    }
                    if let writeErr = writeSnapshotFile(entries, to: snapPath) {
                        recordSummary(.error(writeErr))
                        return .error(writeErr)
                    }
                    recordSummary(.updated)
                    return .updated
                }
                let outcome = SnapshotMatchOutcome.mismatched(expected: existing, actual: actualFormatted)
                recordSummary(outcome)
                return outcome
            }

            // New snapshot: write it cleanly to `.snap`
            entries[key] = actualFormatted
            registryLock.withLock {
                loadedSnapshots[snapPath] = entries
                dirtyFiles.insert(snapPath)
            }
            if let writeErr = writeSnapshotFile(entries, to: snapPath) {
                recordSummary(.error(writeErr))
                return .error(writeErr)
            }
            recordSummary(.created)
            return .created
        }
    }

    /// Matches or updates a raw file snapshot (`toMatchFileSnapshot(filePath)`).
    public func matchFileSnapshot(
        testFile: String,
        relativeFilePath: String,
        actualContent: String,
        updateSnapshots: Bool
    ) -> SnapshotMatchOutcome {
        let safeTestPath: String
        switch sandbox.resolvePath(testFile, relativeTo: cwd) {
        case let .success(p):
            safeTestPath = p
        case let .failure(err):
            recordSummary(.error(err.localizedDescription))
            return .error(err.localizedDescription)
        }

        let testDir = (safeTestPath as NSString).deletingLastPathComponent
        let targetPath: String
        switch sandbox.resolvePath(relativeFilePath, relativeTo: testDir) {
        case let .success(p):
            targetPath = p
        case let .failure(err):
            recordSummary(.error(err.localizedDescription))
            return .error(err.localizedDescription)
        }

        let lock = lockForFile(targetPath)
        return lock.withLock {
            let fm = FileManager.default
            let exists = fm.fileExists(atPath: targetPath)
            if exists {
                let existing: String
                do {
                    existing = try String(contentsOfFile: targetPath, encoding: .utf8)
                } catch {
                    let msg = "Failed to read file snapshot '\(targetPath)': \(error.localizedDescription)"
                    recordSummary(.error(msg))
                    return .error(msg)
                }
                if existing == actualContent {
                    recordSummary(.matched)
                    return .matched
                }
                if !updateSnapshots {
                    let outcome = SnapshotMatchOutcome.mismatched(expected: existing, actual: actualContent)
                    recordSummary(outcome)
                    return outcome
                }
            }

            // Re-verify sandbox containment before creating parent directories or writing.
            guard case let .success(verifiedPath) = sandbox.resolvePath(targetPath, relativeTo: cwd) else {
                let msg = "sandbox error: file snapshot write path '\(targetPath)' escapes sandbox root"
                recordSummary(.error(msg))
                return .error(msg)
            }
            let dir = (verifiedPath as NSString).deletingLastPathComponent
            guard case .success = sandbox.resolvePath(dir, relativeTo: cwd) else {
                let msg = "sandbox error: file snapshot directory '\(dir)' escapes sandbox root"
                recordSummary(.error(msg))
                return .error(msg)
            }

            do {
                try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
                try Data(actualContent.utf8).write(to: URL(fileURLWithPath: verifiedPath), options: .atomic)
                let outcome: SnapshotMatchOutcome = exists ? .updated : .created
                recordSummary(outcome)
                return outcome
            } catch {
                let msg = "Failed to write file snapshot '\(verifiedPath)': \(error.localizedDescription)"
                recordSummary(.error(msg))
                return .error(msg)
            }
        }
    }

    /// Matches or updates an inline snapshot (`toMatchInlineSnapshot(...)`).
    public func matchInlineSnapshot(
        testFile: String,
        actualFormatted: String,
        expectedInline: String?,
        callIndex: Int,
        updateSnapshots: Bool,
        allowInlineRewrite: Bool = true
    ) -> SnapshotMatchOutcome {
        let safeTestPath: String
        switch sandbox.resolvePath(testFile, relativeTo: cwd) {
        case let .success(p):
            safeTestPath = p
        case let .failure(err):
            recordSummary(.error(err.localizedDescription))
            return .error(err.localizedDescription)
        }

        if let expectedInline {
            let normalizedExpected = Self.normalizeInlineString(expectedInline)
            let normalizedActual = Self.normalizeInlineString(actualFormatted)
            if normalizedExpected == normalizedActual {
                recordSummary(.matched)
                return .matched
            }
            if !updateSnapshots {
                let outcome = SnapshotMatchOutcome.mismatched(expected: normalizedExpected, actual: normalizedActual)
                recordSummary(outcome)
                return outcome
            }
        }

        if !allowInlineRewrite {
            let err = "Cannot rewrite inline snapshot when tests are skipped or filtered (run full file without -t/.only/.skip)."
            recordSummary(.error(err))
            return .error(err)
        }

        // Update inline snapshot in source file when `expectedInline == nil` or `updateSnapshots == true`
        let lock = lockForFile(safeTestPath)
        return lock.withLock {
            do {
                let source = try String(contentsOfFile: safeTestPath, encoding: .utf8)
                guard let updatedSource = Self.replaceInlineSnapshotCall(
                    in: source,
                    callIndex: callIndex,
                    newValue: actualFormatted
                ) else {
                    if let expectedInline {
                        let outcome = SnapshotMatchOutcome.mismatched(expected: expectedInline, actual: actualFormatted)
                        recordSummary(outcome)
                        return outcome
                    }
                    let err = "Unable to locate inline snapshot call site in '\(safeTestPath)'"
                    recordSummary(.error(err))
                    return .error(err)
                }
                try Data(updatedSource.utf8).write(to: URL(fileURLWithPath: safeTestPath), options: .atomic)
                let outcome: SnapshotMatchOutcome = (expectedInline == nil) ? .created : .updated
                recordSummary(outcome)
                return outcome
            } catch {
                let err = "Failed to update inline snapshot '\(safeTestPath)': \(error.localizedDescription)"
                recordSummary(.error(err))
                return .error(err)
            }
        }
    }

    public func currentSummary() -> SnapshotRunSummary {
        registryLock.withLock { summary }
    }

    // MARK: - `.snap` v1 Codec

    static func readSnapshotFile(at path: String) -> [String: String] {
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
            return [:]
        }
        return parseSnapshotContent(raw)
    }

    static func parseSnapshotContent(_ content: String) -> [String: String] {
        var result: [String: String] = [:]
        let chars = Array(content)
        let n = chars.count
        var i = 0

        let marker = Array("exports[`")
        while i + marker.count <= n {
            if chars[i..<(i + marker.count)].elementsEqual(marker) {
                i += marker.count
                guard let (key, afterKey) = readBacktickBody(chars, from: i) else { break }
                i = afterKey
                // Expect `] = \``
                while i < n && chars[i] != "`" {
                    i += 1
                }
                guard i < n && chars[i] == "`" else { break }
                i += 1
                guard let (val, afterVal) = readBacktickBody(chars, from: i) else { break }
                result[unescapeTemplateLiteral(key)] = unescapeTemplateLiteral(val)
                i = afterVal
            } else {
                i += 1
            }
        }
        return result
    }

    static func serializeSnapshotEntries(_ entries: [String: String]) -> String {
        var lines: [String] = [
            "// Vitest Snapshot v1, https://vitest.dev/guide/snapshot.html",
            "",
        ]
        for key in entries.keys.sorted() {
            let val = entries[key] ?? ""
            let escKey = escapeTemplateLiteral(key)
            let escVal = escapeTemplateLiteral(val)
            lines.append("exports[`\(escKey)`] = `\(escVal)`;")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private func writeSnapshotFile(_ entries: [String: String], to snapPath: String) -> String? {
        // Re-verify sandbox containment immediately prior to filesystem write.
        guard case let .success(verifiedPath) = sandbox.resolvePath(snapPath, relativeTo: cwd) else {
            return "sandbox error: snapshot write path '\(snapPath)' escapes sandbox root"
        }
        let dir = (verifiedPath as NSString).deletingLastPathComponent
        guard case .success = sandbox.resolvePath(dir, relativeTo: cwd) else {
            return "sandbox error: snapshot directory '\(dir)' escapes sandbox root"
        }

        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let content = Self.serializeSnapshotEntries(entries)
            try Data(content.utf8).write(to: URL(fileURLWithPath: verifiedPath), options: .atomic)
            return nil
        } catch {
            return "Failed to write snapshot '\(verifiedPath)': \(error.localizedDescription)"
        }
    }

    private func lockForFile(_ path: String) -> NSLock {
        registryLock.withLock {
            if let existing = fileLocks[path] {
                return existing
            }
            let created = NSLock()
            fileLocks[path] = created
            return created
        }
    }

    private func recordSummary(_ outcome: SnapshotMatchOutcome) {
        registryLock.withLock {
            switch outcome {
            case .matched:
                summary.matched += 1
            case .created:
                summary.created += 1
            case .updated:
                summary.updated += 1
            case .mismatched, .error:
                summary.failed += 1
            }
        }
    }

    private static func readBacktickBody(_ chars: [Character], from start: Int) -> (String, Int)? {
        var i = start
        let n = chars.count
        var out: [Character] = []
        while i < n {
            let c = chars[i]
            if c == "\\" && i + 1 < n {
                out.append(c)
                out.append(chars[i + 1])
                i += 2
                continue
            }
            if c == "`" {
                return (String(out), i + 1)
            }
            out.append(c)
            i += 1
        }
        return nil
    }

    private static func escapeTemplateLiteral(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "`", with: "\\`")
            .replacingOccurrences(of: "${", with: "\\${")
    }

    private static func unescapeTemplateLiteral(_ s: String) -> String {
        let chars = Array(s)
        var out: [Character] = []
        var i = 0
        while i < chars.count {
            if chars[i] == "\\" && i + 1 < chars.count {
                let next = chars[i + 1]
                if next == "\\" || next == "`" || next == "$" {
                    out.append(next)
                    i += 2
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    private static func normalizeInlineString(_ s: String) -> String {
        if s.hasPrefix("\n") {
            let lines = s.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            let nonEmpty = lines.dropFirst().filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let minIndent = nonEmpty.map { $0.prefix(while: { $0 == " " || $0 == "\t" }).count }.min() ?? 0
            let stripped = lines.dropFirst().dropLast(lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true ? 1 : 0).map { line -> String in
                if line.count >= minIndent {
                    return String(line.dropFirst(minIndent))
                }
                return line.trimmingCharacters(in: .whitespaces)
            }
            return stripped.joined(separator: "\n")
        }
        return s
    }

    static func replaceInlineSnapshotCall(
        in source: String,
        callIndex: Int,
        newValue: String
    ) -> String? {
        let chars = Array(source)
        let n = chars.count
        let needle = Array("toMatchInlineSnapshot(")
        var i = 0
        var currentIndex = 0

        while i < n {
            if let skipped = FallbackScriptTransformer.skipLiteralOrComment(chars, at: i) {
                i = skipped
                continue
            }

            if i + needle.count <= n,
               chars[i..<(i + needle.count)].elementsEqual(needle)
            {
                let prevIsIdent = i > 0 && FallbackScriptTransformer.isIdentCont(chars[i - 1])
                if !prevIsIdent {
                    if currentIndex == callIndex {
                        let argsStart = i + needle.count
                        guard let argsEnd = findClosingParenIndex(in: chars, from: argsStart) else {
                            return nil
                        }
                        let replacement = Array("`\(escapeTemplateLiteral(newValue))`")
                        var updated = Array(chars[..<argsStart])
                        updated.append(contentsOf: replacement)
                        updated.append(contentsOf: chars[argsEnd...])
                        return String(updated)
                    }
                    currentIndex += 1
                }
            }
            i += 1
        }
        return nil
    }

    private static func findClosingParenIndex(in chars: [Character], from start: Int) -> Int? {
        var i = start
        let n = chars.count
        var depth = 1

        while i < n {
            if let skipped = FallbackScriptTransformer.skipLiteralOrComment(chars, at: i) {
                i = skipped
                continue
            }
            let ch = chars[i]
            if ch == "(" {
                depth += 1
            } else if ch == ")" {
                depth -= 1
                if depth == 0 {
                    return i
                }
            }
            i += 1
        }
        return nil
    }
}
