import Darwin
import Foundation
import VibeArborContracts

/// Synthesizes bounded, sandbox-safe unified diff previews for untracked files reported by `GitRepoStatus`,
/// because `libgit2` `diff_tree_to_workdir_with_index` only emits patches for tracked files.
public enum GitUntrackedDiffBuilder: Sendable {
    public static let maxPreviewFileBytes: Int = 256 * 1024
    public static let maxPreviewLines: Int = 2_000

    /// Summarizes unique changed file paths across `status` and `diffs` alongside total added/deleted lines.
    public static func summarize(status: GitRepoStatus?, diffs: [GitDiffEntry]) -> GitDiffSummary {
        var uniquePaths = Set<String>()
        for change in status?.changes ?? [] where !change.path.isEmpty {
            uniquePaths.insert(change.path)
        }
        var additions = 0
        var deletions = 0
        for entry in diffs {
            if !entry.path.isEmpty {
                uniquePaths.insert(entry.path)
            }
            additions += max(0, entry.additions)
            deletions += max(0, entry.deletions)
        }
        return GitDiffSummary(
            changedFileCount: uniquePaths.count,
            additions: additions,
            deletions: deletions
        )
    }

    public static func mergeUntrackedDiffs(
        status: GitRepoStatus,
        existingDiffs: [GitDiffEntry],
        repoPath: String
    ) -> [GitDiffEntry] {
        guard let canonicalRoot = WorktreeFileTreeEngine.canonicalPath(for: repoPath) else {
            return existingDiffs
        }

        var seenPaths = Set(existingDiffs.map(\.path))
        var synthesized: [GitDiffEntry] = []

        for change in status.changes where change.status == .untracked {
            let relativePath = change.path
            guard !relativePath.isEmpty,
                  seenPaths.insert(relativePath).inserted
            else {
                continue
            }

            let rawCandidate = (canonicalRoot as NSString).appendingPathComponent(relativePath)
            guard let safePath = WorktreeFileTreeEngine.resolveSafePath(rawCandidate, insideRoot: canonicalRoot),
                  safePath != canonicalRoot,
                  isRegularFile(atPath: safePath)
            else {
                continue
            }

            if let entry = buildEntry(relativePath: relativePath, absolutePath: safePath) {
                synthesized.append(entry)
            }
        }

        return synthesized.isEmpty ? existingDiffs : existingDiffs + synthesized
    }

    private static func isRegularFile(atPath path: String) -> Bool {
        var fileStat = stat()
        guard stat(path, &fileStat) == 0 else { return false }
        return (fileStat.st_mode & S_IFMT) == S_IFREG
    }

    private static func buildEntry(relativePath: String, absolutePath: String) -> GitDiffEntry? {
        guard let handle = FileHandle(forReadingAtPath: absolutePath) else {
            return nil
        }
        defer { try? handle.close() }

        let rawData: Data
        do {
            rawData = (try handle.read(upToCount: maxPreviewFileBytes + 1)) ?? Data()
        } catch {
            return nil
        }

        let wasByteTruncated = rawData.count > maxPreviewFileBytes
        let previewData = wasByteTruncated ? rawData.prefix(maxPreviewFileBytes) : rawData[...]

        if previewData.isEmpty {
            let patch = """
            diff --git a/\(relativePath) b/\(relativePath)
            new file mode 100644
            --- /dev/null
            +++ b/\(relativePath)
            (empty untracked file)
            """
            return GitDiffEntry(path: relativePath, oldPath: nil, patch: patch, additions: 0, deletions: 0)
        }

        let totalFileBytes: Int64 = {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: absolutePath),
               let size = attrs[.size] as? NSNumber
            {
                return size.int64Value
            }
            return Int64(rawData.count)
        }()

        if previewData.contains(0) {
            return binaryEntry(relativePath: relativePath, byteCount: totalFileBytes)
        }

        guard let text = decodeUTF8(previewData, allowTrimmingIncompleteSuffix: wasByteTruncated) else {
            return binaryEntry(relativePath: relativePath, byteCount: totalFileBytes)
        }

        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var allLines = normalized.components(separatedBy: "\n")
        if normalized.hasSuffix("\n"), allLines.last == "" {
            allLines.removeLast()
        }

        let wasLineTruncated = allLines.count > maxPreviewLines
        let renderedLines = wasLineTruncated ? Array(allLines.prefix(maxPreviewLines)) : allLines

        var patchLines: [String] = [
            "diff --git a/\(relativePath) b/\(relativePath)",
            "new file mode 100644",
            "--- /dev/null",
            "+++ b/\(relativePath)",
            "@@ -0,0 +1,\(renderedLines.count) @@",
        ]
        patchLines.reserveCapacity(patchLines.count + renderedLines.count + 1)
        for line in renderedLines {
            patchLines.append("+\(line)")
        }
        if wasByteTruncated || wasLineTruncated {
            patchLines.append("... (untracked file preview truncated)")
        }

        return GitDiffEntry(
            path: relativePath,
            oldPath: nil,
            patch: patchLines.joined(separator: "\n"),
            additions: renderedLines.count,
            deletions: 0
        )
    }

    private static func decodeUTF8(_ data: Data.SubSequence, allowTrimmingIncompleteSuffix: Bool) -> String? {
        if let decoded = String(data: data, encoding: .utf8) {
            return decoded
        }
        guard allowTrimmingIncompleteSuffix else {
            return nil
        }
        let maxTrim = min(3, data.count)
        for trim in 1...maxTrim {
            let trimmed = data.dropLast(trim)
            if let decoded = String(data: trimmed, encoding: .utf8) {
                return decoded
            }
        }
        return nil
    }

    private static func binaryEntry(relativePath: String, byteCount: Int64) -> GitDiffEntry {
        let formattedSize = ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
        let patch = """
        diff --git a/\(relativePath) b/\(relativePath)
        new file mode 100644
        Binary file (untracked, \(formattedSize))
        """
        return GitDiffEntry(path: relativePath, oldPath: nil, patch: patch, additions: 0, deletions: 0)
    }
}
