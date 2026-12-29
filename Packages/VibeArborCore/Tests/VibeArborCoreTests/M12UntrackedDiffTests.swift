import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("M12 Untracked Diff Builder")
struct M12UntrackedDiffTests {
    private func makeTempRepo() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-untracked-diff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Synthesizes unified diffs for untracked text files with and without trailing newline and avoids duplicates")
    func synthesizesTextDiffsAndPreservesTracked() throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let docsDir = repo.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try Data("test\n".utf8).write(to: docsDir.appendingPathComponent("test.md"))
        try Data("hello\r\nworld".utf8).write(to: repo.appendingPathComponent("notes.txt"))

        let existing = [
            GitDiffEntry(
                path: "tracked.ts",
                oldPath: nil,
                patch: "@@ -1 +1 @@\n-old\n+new",
                additions: 1,
                deletions: 1
            ),
            GitDiffEntry(
                path: "docs/test.md",
                oldPath: nil,
                patch: "@@ -0,0 +1 @@\n+existing",
                additions: 1,
                deletions: 0
            ),
        ]
        let status = GitRepoStatus(
            branch: "main",
            headOID: "abc1234",
            isDetached: false,
            changes: [
                GitFileChange(path: "docs/test.md", status: .untracked, staged: false),
                GitFileChange(path: "notes.txt", status: .untracked, staged: false),
                GitFileChange(path: "notes.txt", status: .untracked, staged: false),
            ]
        )

        let merged = GitUntrackedDiffBuilder.mergeUntrackedDiffs(
            status: status,
            existingDiffs: existing,
            repoPath: repo.path
        )

        #expect(merged.count == 3)
        #expect(merged[0].path == "tracked.ts")
        #expect(merged[1].path == "docs/test.md")
        #expect(merged[1].patch.contains("+existing"))

        let notes = merged[2]
        #expect(notes.path == "notes.txt")
        #expect(notes.additions == 2)
        #expect(notes.deletions == 0)
        #expect(notes.patch.contains("new file mode 100644"))
        #expect(notes.patch.contains("@@ -0,0 +1,2 @@"))
        #expect(notes.patch.contains("+hello\n+world"))

        // Without pre-existing docs/test.md entry
        let fresh = GitUntrackedDiffBuilder.mergeUntrackedDiffs(
            status: GitRepoStatus(
                branch: "main",
                headOID: nil,
                isDetached: false,
                changes: [GitFileChange(path: "docs/test.md", status: .untracked, staged: false)]
            ),
            existingDiffs: [],
            repoPath: repo.path
        )
        #expect(fresh.count == 1)
        #expect(fresh[0].additions == 1)
        #expect(fresh[0].deletions == 0)
        #expect(fresh[0].patch.contains("+test"))
    }

    @Test("Handles empty and binary untracked files cleanly")
    func handlesEmptyAndBinaryFiles() throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        try Data().write(to: repo.appendingPathComponent("empty.md"))
        try Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02]).write(to: repo.appendingPathComponent("image.bin"))

        let status = GitRepoStatus(
            branch: "main",
            headOID: nil,
            isDetached: false,
            changes: [
                GitFileChange(path: "empty.md", status: .untracked, staged: false),
                GitFileChange(path: "image.bin", status: .untracked, staged: false),
            ]
        )

        let merged = GitUntrackedDiffBuilder.mergeUntrackedDiffs(
            status: status,
            existingDiffs: [],
            repoPath: repo.path
        )

        #expect(merged.count == 2)
        #expect(merged[0].additions == 0)
        #expect(merged[0].patch.contains("(empty untracked file)"))
        #expect(merged[1].additions == 0)
        #expect(merged[1].patch.contains("Binary file (untracked,"))
    }

    @Test("Bounds oversized untracked files by line count and byte limit with truncation marker")
    func boundsOversizedFiles() throws {
        let repo = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        let manyLines = (1...2_500).map { "line-\($0)" }.joined(separator: "\n") + "\n"
        try Data(manyLines.utf8).write(to: repo.appendingPathComponent("many-lines.txt"))

        let hugeLine = String(repeating: "a", count: GitUntrackedDiffBuilder.maxPreviewFileBytes + 5_000)
        try Data(hugeLine.utf8).write(to: repo.appendingPathComponent("huge-bytes.txt"))

        let status = GitRepoStatus(
            branch: "main",
            headOID: nil,
            isDetached: false,
            changes: [
                GitFileChange(path: "many-lines.txt", status: .untracked, staged: false),
                GitFileChange(path: "huge-bytes.txt", status: .untracked, staged: false),
            ]
        )

        let merged = GitUntrackedDiffBuilder.mergeUntrackedDiffs(
            status: status,
            existingDiffs: [],
            repoPath: repo.path
        )

        #expect(merged.count == 2)
        #expect(merged[0].additions == GitUntrackedDiffBuilder.maxPreviewLines)
        #expect(merged[0].patch.contains("(untracked file preview truncated)"))
        #expect(merged[1].patch.contains("(untracked file preview truncated)"))
    }

    @Test("Skips traversal paths and symlinks escaping the repository sandbox")
    func blocksTraversalAndEscapingSymlinks() throws {
        let repo = try makeTempRepo()
        let outside = try makeTempRepo()
        defer {
            try? FileManager.default.removeItem(at: repo)
            try? FileManager.default.removeItem(at: outside)
        }

        let secret = outside.appendingPathComponent("secret.txt")
        try Data("TOP_SECRET\n".utf8).write(to: secret)
        let escapeLink = repo.appendingPathComponent("escape.txt")
        try FileManager.default.createSymbolicLink(atPath: escapeLink.path, withDestinationPath: secret.path)

        let status = GitRepoStatus(
            branch: "main",
            headOID: nil,
            isDetached: false,
            changes: [
                GitFileChange(path: "../escape.txt", status: .untracked, staged: false),
                GitFileChange(path: "escape.txt", status: .untracked, staged: false),
            ]
        )

        let merged = GitUntrackedDiffBuilder.mergeUntrackedDiffs(
            status: status,
            existingDiffs: [],
            repoPath: repo.path
        )

        #expect(merged.isEmpty)
    }
}
