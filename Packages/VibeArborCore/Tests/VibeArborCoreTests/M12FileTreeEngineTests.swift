import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("M12.3 WorktreeFileTreeEngine")
struct M12FileTreeEngineTests {
    private func makeTempWorktree() throws -> (worktreeURL: URL, outsideURL: URL, cleanup: () -> Void) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("m12-filetree-\(UUID().uuidString)", isDirectory: true)
        let worktree = base.appendingPathComponent("repo", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        return (worktree, outside, { try? FileManager.default.removeItem(at: base) })
    }

    @Test("buildTree sorts dirs before files, compacts single-child chains, excludes build/internal/git dirs, and guards symlinks")
    func buildTreeSortingCompactionExclusionsAndSymlinks() throws {
        let (wt, outside, cleanup) = try makeTempWorktree()
        defer { cleanup() }

        // Excluded directories
        try FileManager.default.createDirectory(at: wt.appendingPathComponent(".git/objects"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: wt.appendingPathComponent(".git/HEAD"))
        try FileManager.default.createDirectory(at: wt.appendingPathComponent("node_modules/pkg"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: wt.appendingPathComponent("node_modules/pkg/index.js"))
        try FileManager.default.createDirectory(at: wt.appendingPathComponent(".bun/cache"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wt.appendingPathComponent("VibeArborInternal.noindex/db"), withIntermediateDirectories: true)

        // Single-child compacted chain: Packages/VibeArborCore/Sources/App.swift
        let sourcesDir = wt.appendingPathComponent("Packages/VibeArborCore/Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: sourcesDir, withIntermediateDirectories: true)
        try Data("struct App {}\n".utf8).write(to: sourcesDir.appendingPathComponent("App.swift"))

        // Additional dirs and root files to verify sorting (dirs before files, case-insensitive)
        let alphaDir = wt.appendingPathComponent("alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: alphaDir, withIntermediateDirectories: true)
        try Data("a\n".utf8).write(to: alphaDir.appendingPathComponent("notes.md"))
        try Data("# README\n".utf8).write(to: wt.appendingPathComponent("README.md"))
        try Data("{}".utf8).write(to: wt.appendingPathComponent(".env"))

        // Escaping symlink (must be ignored) & looping symlink inside root (must not hang)
        try Data("secret".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(
            atPath: wt.appendingPathComponent("escape-link.txt").path,
            withDestinationPath: outside.appendingPathComponent("secret.txt").path
        )
        try FileManager.default.createSymbolicLink(
            atPath: alphaDir.appendingPathComponent("loop-to-root").path,
            withDestinationPath: wt.path
        )
        try FileManager.default.createSymbolicLink(
            atPath: wt.appendingPathComponent("link-to-git").path,
            withDestinationPath: wt.appendingPathComponent(".git").path
        )
        try FileManager.default.createSymbolicLink(
            atPath: wt.appendingPathComponent("link-to-node-modules").path,
            withDestinationPath: wt.appendingPathComponent("node_modules").path
        )

        let nodes = WorktreeFileTreeEngine.buildTree(inside: wt.path)
        let topNames = nodes.map(\.displayName)
        #expect(topNames == ["alpha", "Packages / VibeArborCore / Sources", ".env", "README.md"])
        #expect(!topNames.contains("link-to-git"))
        #expect(!topNames.contains("link-to-node-modules"))

        let envNode = nodes.first(where: { $0.displayName == ".env" })
        #expect(envNode?.isHiddenOrIgnored == true)

        let compacted = nodes.first(where: { $0.displayName == "Packages / VibeArborCore / Sources" })
        #expect(compacted?.isDirectory == true)
        #expect(compacted?.relativePath == "Packages/VibeArborCore/Sources")
        #expect(compacted?.children.map(\.displayName) == ["App.swift"])

        let listedFiles = WorktreeFileTreeEngine.listFiles(inside: wt.path)
        #expect(!listedFiles.contains(where: { $0.contains("secret.txt") || $0.contains(".git") || $0.contains("node_modules") }))
        #expect(listedFiles.count == 4)
    }

    @Test("gitBadges maps statuses and propagates .containsChanges through compacted directory chains")
    func gitBadgesAndUpwardPropagation() throws {
        let (wt, _, cleanup) = try makeTempWorktree()
        defer { cleanup() }

        let nestedDir = wt.appendingPathComponent("Packages/Core/Sources", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try Data("let a = 1\n".utf8).write(to: nestedDir.appendingPathComponent("FileA.swift"))
        try Data("let b = 2\n".utf8).write(to: nestedDir.appendingPathComponent("FileB.swift"))
        try Data("clean\n".utf8).write(to: wt.appendingPathComponent("Clean.swift"))

        let status = GitRepoStatus(
            branch: "feat/tree",
            changes: [
                GitFileChange(path: "Packages/Core/Sources/FileA.swift", status: .modified, staged: false),
                GitFileChange(path: "Packages/Core/Sources/FileB.swift", status: .untracked, staged: false),
                GitFileChange(path: "Packages/Core/Sources/Deleted.swift", status: .deleted, staged: true),
            ]
        )

        let badges = WorktreeFileTreeEngine.gitBadges(from: status)
        #expect(badges["Packages/Core/Sources/FileA.swift"] == .modified)
        #expect(badges["Packages/Core/Sources/FileB.swift"] == .untracked)
        #expect(badges["Packages/Core/Sources/Deleted.swift"] == .deleted)

        let nodes = WorktreeFileTreeEngine.buildTree(inside: wt.path, gitStatusByRelativePath: badges)
        let compacted = try #require(nodes.first(where: { $0.relativePath == "Packages/Core/Sources" }))
        #expect(compacted.gitBadge == .containsChanges)
        #expect(compacted.children.first(where: { $0.displayName == "FileA.swift" })?.gitBadge == .modified)
        #expect(compacted.children.first(where: { $0.displayName == "FileB.swift" })?.gitBadge == .untracked)
        #expect(nodes.first(where: { $0.displayName == "Clean.swift" })?.gitBadge == nil)
    }

    @Test("flatten respects expandedPaths and auto-expands ancestor chains during search filtering")
    func flattenSearchAndExpansion() throws {
        let (wt, _, cleanup) = try makeTempWorktree()
        defer { cleanup() }

        let dirA = wt.appendingPathComponent("src/features", isDirectory: true)
        let dirB = wt.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: dirA.appendingPathComponent("AuthView.swift"))
        try Data("x".utf8).write(to: dirB.appendingPathComponent("Guide.md"))

        let nodes = WorktreeFileTreeEngine.buildTree(inside: wt.path)

        let collapsedRows = WorktreeFileTreeEngine.flatten(nodes: nodes, expandedPaths: [])
        #expect(collapsedRows.count == 2)
        #expect(collapsedRows.allSatisfy { $0.depth == 0 && !$0.isExpanded })

        let searchRows = WorktreeFileTreeEngine.flatten(nodes: nodes, expandedPaths: [], searchQuery: "authview")
        #expect(searchRows.map(\.node.displayName) == ["src / features", "AuthView.swift"])
        #expect(searchRows[0].isExpanded == true)
        #expect(searchRows[1].depth == 1)
    }

    @Test("createFile and createFolder enforce sandbox, support root/selected dir/nested relative paths, and reject duplicates")
    func createFileAndFolder() throws {
        let (wt, outside, cleanup) = try makeTempWorktree()
        defer { cleanup() }

        let subDir = wt.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let rootFile = try WorktreeFileTreeEngine.createFile(named: "Package.swift", inDirectory: nil, worktreeRoot: wt.path)
        #expect(FileManager.default.fileExists(atPath: rootFile))

        let nestedFile = try WorktreeFileTreeEngine.createFile(named: "ui/Button.swift", inDirectory: subDir.path, worktreeRoot: wt.path)
        #expect(nestedFile.hasSuffix("/src/ui/Button.swift"))
        #expect(FileManager.default.fileExists(atPath: nestedFile))

        let createdFolder = try WorktreeFileTreeEngine.createFolder(named: "models/v2", inDirectory: nil, worktreeRoot: wt.path)
        #expect(createdFolder.hasSuffix("/models/v2"))

        #expect(throws: WorktreeFileTreeError.self) {
            _ = try WorktreeFileTreeEngine.createFile(named: "Package.swift", inDirectory: nil, worktreeRoot: wt.path)
        }
        #expect(throws: WorktreeFileTreeError.self) {
            _ = try WorktreeFileTreeEngine.createFile(named: "../escape.txt", inDirectory: subDir.path, worktreeRoot: wt.path)
        }
        #expect(throws: WorktreeFileTreeError.self) {
            _ = try WorktreeFileTreeEngine.createFile(named: ".git/hooks/pre-commit", inDirectory: nil, worktreeRoot: wt.path)
        }
        #expect(throws: WorktreeFileTreeError.self) {
            _ = try WorktreeFileTreeEngine.createFolder(named: "VibeArborInternal.noindex", inDirectory: nil, worktreeRoot: wt.path)
        }
        #expect(throws: WorktreeFileTreeError.self) {
            _ = try WorktreeFileTreeEngine.createFile(named: "bad.txt", inDirectory: outside.path, worktreeRoot: wt.path)
        }
    }

    @Test("renameItem handles case-only APFS renames, blocks collisions, and protects root/multi-segment names")
    func renameItemBehavior() throws {
        let (wt, _, cleanup) = try makeTempWorktree()
        defer { cleanup() }

        let fileA = try WorktreeFileTreeEngine.createFile(named: "helper.swift", inDirectory: nil, worktreeRoot: wt.path)
        let fileB = try WorktreeFileTreeEngine.createFile(named: "Other.swift", inDirectory: nil, worktreeRoot: wt.path)

        let caseRenamed = try WorktreeFileTreeEngine.renameItem(atPath: fileA, toNewName: "Helper.swift", worktreeRoot: wt.path)
        #expect(URL(fileURLWithPath: caseRenamed).lastPathComponent == "Helper.swift")
        #expect(FileManager.default.fileExists(atPath: caseRenamed))

        #expect(throws: WorktreeFileTreeError.self) {
            _ = try WorktreeFileTreeEngine.renameItem(atPath: caseRenamed, toNewName: URL(fileURLWithPath: fileB).lastPathComponent, worktreeRoot: wt.path)
        }
        #expect(throws: WorktreeFileTreeError.cannotModifyRoot) {
            _ = try WorktreeFileTreeEngine.renameItem(atPath: wt.path, toNewName: "renamed-root", worktreeRoot: wt.path)
        }
        #expect(throws: WorktreeFileTreeError.self) {
            _ = try WorktreeFileTreeEngine.renameItem(atPath: caseRenamed, toNewName: "sub/Helper.swift", worktreeRoot: wt.path)
        }
    }

    @Test("moveItem moves files and folders safely, blocks self/descendant cycles, and handles no-op same parent")
    func moveItemBehavior() throws {
        let (wt, _, cleanup) = try makeTempWorktree()
        defer { cleanup() }

        let folderA = try WorktreeFileTreeEngine.createFolder(named: "FolderA", inDirectory: nil, worktreeRoot: wt.path)
        let nestedDir = try WorktreeFileTreeEngine.createFolder(named: "Nested", inDirectory: folderA, worktreeRoot: wt.path)
        let folderB = try WorktreeFileTreeEngine.createFolder(named: "FolderB", inDirectory: nil, worktreeRoot: wt.path)
        let rootFile = try WorktreeFileTreeEngine.createFile(named: "Item.swift", inDirectory: nil, worktreeRoot: wt.path)

        // Same parent -> clean no-op
        let sameParent = try WorktreeFileTreeEngine.moveItem(fromPath: rootFile, toDirectory: wt.path, worktreeRoot: wt.path)
        #expect(sameParent == rootFile)

        // Move file to FolderA
        let movedToA = try WorktreeFileTreeEngine.moveItem(fromPath: rootFile, toDirectory: folderA, worktreeRoot: wt.path)
        #expect(movedToA.hasSuffix("/FolderA/Item.swift"))

        // Move file back to root
        let movedToRoot = try WorktreeFileTreeEngine.moveItem(fromPath: movedToA, toDirectory: wt.path, worktreeRoot: wt.path)
        #expect(movedToRoot.hasSuffix("/Item.swift"))

        // Move FolderA into FolderB
        let movedFolder = try WorktreeFileTreeEngine.moveItem(fromPath: folderA, toDirectory: folderB, worktreeRoot: wt.path)
        #expect(movedFolder.hasSuffix("/FolderB/FolderA"))
        let movedNested = (movedFolder as NSString).appendingPathComponent("Nested")
        #expect(FileManager.default.fileExists(atPath: movedNested))

        // Anti-cycle: moving FolderB into itself or descendant must throw
        #expect(throws: WorktreeFileTreeError.cannotMoveIntoSelfOrDescendant) {
            _ = try WorktreeFileTreeEngine.moveItem(fromPath: folderB, toDirectory: folderB, worktreeRoot: wt.path)
        }
        #expect(throws: WorktreeFileTreeError.cannotMoveIntoSelfOrDescendant) {
            _ = try WorktreeFileTreeEngine.moveItem(fromPath: folderB, toDirectory: movedNested, worktreeRoot: wt.path)
        }

        // Collision check
        let dupInFolder = try WorktreeFileTreeEngine.createFile(named: "Item.swift", inDirectory: folderB, worktreeRoot: wt.path)
        #expect(FileManager.default.fileExists(atPath: dupInFolder))
        #expect(throws: WorktreeFileTreeError.self) {
            _ = try WorktreeFileTreeEngine.moveItem(fromPath: movedToRoot, toDirectory: folderB, worktreeRoot: wt.path)
        }

        // Protected .git and root
        let gitDir = wt.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        #expect(throws: WorktreeFileTreeError.self) {
            _ = try WorktreeFileTreeEngine.moveItem(fromPath: gitDir.path, toDirectory: folderB, worktreeRoot: wt.path)
        }
        #expect(throws: WorktreeFileTreeError.cannotModifyRoot) {
            _ = try WorktreeFileTreeEngine.moveItem(fromPath: wt.path, toDirectory: folderB, worktreeRoot: wt.path)
        }
        _ = nestedDir
    }

    @Test("deleteItem blocks root and protected paths while removing nested folders")
    func deleteItemBehavior() throws {
        let (wt, _, cleanup) = try makeTempWorktree()
        defer { cleanup() }

        let folder = try WorktreeFileTreeEngine.createFolder(named: "ToDelete/Inner", inDirectory: nil, worktreeRoot: wt.path)
        _ = try WorktreeFileTreeEngine.createFile(named: "Leaf.swift", inDirectory: folder, worktreeRoot: wt.path)
        let topDeletePath = wt.appendingPathComponent("ToDelete").path
        try WorktreeFileTreeEngine.deleteItem(atPath: topDeletePath, worktreeRoot: wt.path)
        #expect(!FileManager.default.fileExists(atPath: topDeletePath))

        let gitDir = wt.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        #expect(throws: WorktreeFileTreeError.self) {
            try WorktreeFileTreeEngine.deleteItem(atPath: gitDir.path, worktreeRoot: wt.path)
        }
        #expect(throws: WorktreeFileTreeError.cannotModifyRoot) {
            try WorktreeFileTreeEngine.deleteItem(atPath: wt.path, worktreeRoot: wt.path)
        }
    }

    @Test("remapOpenTabPath updates direct and nested paths without touching unrelated siblings")
    func remapOpenTabPathBehavior() {
        #expect(
            WorktreeFileTreeEngine.remapOpenTabPath("/repo/a.swift", movedFrom: "/repo/a.swift", to: "/repo/b.swift")
                == "/repo/b.swift"
        )
        #expect(
            WorktreeFileTreeEngine.remapOpenTabPath("/repo/old/sub/file.ts", movedFrom: "/repo/old", to: "/repo/new")
                == "/repo/new/sub/file.ts"
        )
        #expect(
            WorktreeFileTreeEngine.remapOpenTabPath("/repo/old2/sub/file.ts", movedFrom: "/repo/old", to: "/repo/new")
                == nil
        )
    }
}
