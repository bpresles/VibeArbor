import Darwin
import Foundation
import VibeArborContracts

/// Discrete Git change classification displayed on tree rows in the file explorer.
public enum WorktreeGitBadge: String, Sendable, Equatable {
    case modified = "M"
    case added = "A"
    case untracked = "U"
    case deleted = "D"
    case containsChanges = "•"
}

/// Node in a collapsible worktree file hierarchy.
public struct WorktreeFileTreeNode: Identifiable, Sendable, Equatable {
    public var id: String { path }
    public let displayName: String
    public let path: String
    public let relativePath: String
    public let isDirectory: Bool
    public let isHiddenOrIgnored: Bool
    public let gitBadge: WorktreeGitBadge?
    public let children: [WorktreeFileTreeNode]

    public init(
        displayName: String,
        path: String,
        relativePath: String,
        isDirectory: Bool,
        isHiddenOrIgnored: Bool,
        gitBadge: WorktreeGitBadge?,
        children: [WorktreeFileTreeNode]
    ) {
        self.displayName = displayName
        self.path = path
        self.relativePath = relativePath
        self.isDirectory = isDirectory
        self.isHiddenOrIgnored = isHiddenOrIgnored
        self.gitBadge = gitBadge
        self.children = children
    }
}

/// Flattened row rendered by `WorktreeFileTreeSidebarView`.
public struct FlattenedFileTreeRow: Identifiable, Sendable, Equatable {
    public var id: String { node.path }
    public let node: WorktreeFileTreeNode
    public let depth: Int
    public let isExpanded: Bool
    public let ancestorContinuations: [Bool]

    public init(
        node: WorktreeFileTreeNode,
        depth: Int,
        isExpanded: Bool,
        ancestorContinuations: [Bool]
    ) {
        self.node = node
        self.depth = depth
        self.isExpanded = isExpanded
        self.ancestorContinuations = ancestorContinuations
    }
}

/// Sandbox- and validation-related errors thrown by `WorktreeFileTreeEngine`.
public enum WorktreeFileTreeError: Error, LocalizedError, Sendable, Equatable {
    case invalidWorktreeRoot
    case invalidName(String)
    case outsideSandbox(String)
    case protectedPath(String)
    case alreadyExists(String)
    case destinationNotDirectory(String)
    case cannotMoveIntoSelfOrDescendant
    case cannotModifyRoot
    case operationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidWorktreeRoot:
            return "Worktree root does not exist or is not a directory."
        case let .invalidName(name):
            return "Invalid file or folder name '\(name)'."
        case let .outsideSandbox(path):
            return "Path '\(path)' is outside the active worktree sandbox."
        case let .protectedPath(name):
            return "Protected path '\(name)' cannot be modified."
        case let .alreadyExists(path):
            return "An item already exists at '\(URL(fileURLWithPath: path).lastPathComponent)'."
        case let .destinationNotDirectory(path):
            return "Destination '\(URL(fileURLWithPath: path).lastPathComponent)' is not a directory."
        case .cannotMoveIntoSelfOrDescendant:
            return "Cannot move a directory into itself or one of its subdirectories."
        case .cannotModifyRoot:
            return "The worktree root directory cannot be renamed, moved, or deleted."
        case let .operationFailed(message):
            return message
        }
    }
}

/// Pure, sandbox-enforcing worktree tree builder, flattener, and file-system mutator.
public enum WorktreeFileTreeEngine: Sendable {
    private static let excludedDirectoryNames: Set<String> = [
        ".git",
        "node_modules",
        ".bun",
        "VibeArborInternal.noindex",
    ]

    private static let visuallyIgnoredNames: Set<String> = [
        "build",
        "dist",
        ".build",
    ]

    private static let protectedSegmentNamesLowercased: Set<String> = [
        ".git",
        "vibearborinternal.noindex",
    ]

    // MARK: - Canonicalization & Sandbox Guards

    public static func canonicalPath(for path: String) -> String? {
        guard !path.isEmpty, let cString = realpath(path, nil) else { return nil }
        defer { free(cString) }
        return String(cString: cString)
    }

    public static func resolveSafePath(_ rawPath: String, insideRoot rootPath: String) -> String? {
        guard let canonicalRoot = canonicalPath(for: rootPath),
              let canonicalTarget = canonicalPath(for: rawPath)
        else {
            return nil
        }
        return isPath(canonicalTarget, equalOrInside: canonicalRoot) ? canonicalTarget : nil
    }

    private static func isPath(_ candidate: String, equalOrInside root: String) -> Bool {
        if candidate == root {
            return true
        }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return candidate.hasPrefix(prefix)
    }

    private static func isDirectory(atPath path: String) -> Bool {
        var st = stat()
        guard stat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    private static func entryExistsIncludingSymlink(atPath path: String) -> Bool {
        var st = stat()
        if lstat(path, &st) == 0 {
            return true
        }
        return FileManager.default.fileExists(atPath: path)
    }

    private static func relativePath(of childPath: String, fromRoot canonicalRoot: String) -> String {
        if childPath == canonicalRoot {
            return ""
        }
        let prefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        if childPath.hasPrefix(prefix) {
            return String(childPath.dropFirst(prefix.count))
        }
        return URL(fileURLWithPath: childPath).lastPathComponent
    }

    private static func isProtectedRelativePath(_ relativePath: String) -> String? {
        let components = relativePath.split(separator: "/").map(String.init)
        for component in components {
            if protectedSegmentNamesLowercased.contains(component.lowercased()) {
                return component
            }
        }
        return nil
    }

    private static func isExcludedOrProtectedTarget(_ canonicalTarget: String, insideRoot canonicalRoot: String) -> Bool {
        let rel = relativePath(of: canonicalTarget, fromRoot: canonicalRoot)
        guard !rel.isEmpty else { return false }
        for component in rel.split(separator: "/").map(String.init) {
            if excludedDirectoryNames.contains(component)
                || protectedSegmentNamesLowercased.contains(component.lowercased())
            {
                return true
            }
        }
        return false
    }

    // MARK: - Flat Listing (Global Search)

    public static func listFiles(inside rootPath: String, limit: Int = 500) -> [String] {
        guard limit > 0,
              let canonicalRoot = canonicalPath(for: rootPath),
              isDirectory(atPath: canonicalRoot)
        else {
            return []
        }

        let fileManager = FileManager.default
        var results: [String] = []
        var queue: [String] = [canonicalRoot]
        var visitedDirs = Set<String>([canonicalRoot])

        while !queue.isEmpty && results.count < limit {
            let dir = queue.removeFirst()
            guard let entries = try? fileManager.contentsOfDirectory(atPath: dir) else { continue }
            for entry in entries.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
                if results.count >= limit { break }
                if excludedDirectoryNames.contains(entry) { continue }

                let childPath = (dir as NSString).appendingPathComponent(entry)
                var linkStat = stat()
                guard lstat(childPath, &linkStat) == 0 else { continue }
                let fileType = linkStat.st_mode & S_IFMT

                if fileType == S_IFLNK {
                    guard let resolved = resolveSafePath(childPath, insideRoot: canonicalRoot),
                          !isExcludedOrProtectedTarget(resolved, insideRoot: canonicalRoot)
                    else {
                        continue
                    }
                    var targetStat = stat()
                    guard stat(resolved, &targetStat) == 0 else { continue }
                    let targetType = targetStat.st_mode & S_IFMT
                    if targetType == S_IFDIR {
                        if visitedDirs.insert(resolved).inserted {
                            queue.append(resolved)
                        }
                    } else if targetType == S_IFREG {
                        results.append(resolved)
                    }
                } else if fileType == S_IFDIR {
                    if visitedDirs.insert(childPath).inserted {
                        queue.append(childPath)
                    }
                } else if fileType == S_IFREG {
                    results.append(childPath)
                }
            }
        }

        return results
    }

    // MARK: - Tree Construction & Flattening

    public static func buildTree(
        inside rootPath: String,
        gitStatusByRelativePath: [String: WorktreeGitBadge] = [:],
        compactSingleChildDirectories: Bool = true,
        entryLimit: Int = 2500
    ) -> [WorktreeFileTreeNode] {
        guard entryLimit > 0,
              let canonicalRoot = canonicalPath(for: rootPath),
              isDirectory(atPath: canonicalRoot)
        else {
            return []
        }

        var ancestorDirsWithChanges = Set<String>()
        for relPath in gitStatusByRelativePath.keys {
            let parts = relPath.split(separator: "/").map(String.init)
            guard parts.count > 1 else { continue }
            var current = ""
            for idx in 0..<(parts.count - 1) {
                current = current.isEmpty ? parts[idx] : "\(current)/\(parts[idx])"
                ancestorDirsWithChanges.insert(current)
            }
        }

        var remainingBudget = entryLimit
        var visitedDirs = Set<String>([canonicalRoot])
        let rawNodes = buildChildren(
            inDirectory: canonicalRoot,
            canonicalRoot: canonicalRoot,
            gitStatusByRelativePath: gitStatusByRelativePath,
            ancestorDirsWithChanges: ancestorDirsWithChanges,
            visitedDirs: &visitedDirs,
            remainingBudget: &remainingBudget
        )

        if compactSingleChildDirectories {
            return compact(nodes: rawNodes)
        }
        return rawNodes
    }

    private struct RawEntryCandidate {
        let name: String
        let path: String
        let relativePath: String
        let isDirectory: Bool
    }

    private static func buildChildren(
        inDirectory directoryPath: String,
        canonicalRoot: String,
        gitStatusByRelativePath: [String: WorktreeGitBadge],
        ancestorDirsWithChanges: Set<String>,
        visitedDirs: inout Set<String>,
        remainingBudget: inout Int
    ) -> [WorktreeFileTreeNode] {
        guard remainingBudget > 0,
              let entries = try? FileManager.default.contentsOfDirectory(atPath: directoryPath)
        else {
            return []
        }

        var candidates: [RawEntryCandidate] = []
        candidates.reserveCapacity(entries.count)

        for entry in entries {
            if excludedDirectoryNames.contains(entry) { continue }
            let childPath = (directoryPath as NSString).appendingPathComponent(entry)
            var linkStat = stat()
            guard lstat(childPath, &linkStat) == 0 else { continue }
            let fileType = linkStat.st_mode & S_IFMT

            if fileType == S_IFLNK {
                guard let resolved = resolveSafePath(childPath, insideRoot: canonicalRoot),
                      !isExcludedOrProtectedTarget(resolved, insideRoot: canonicalRoot)
                else {
                    continue
                }
                var targetStat = stat()
                guard stat(resolved, &targetStat) == 0 else { continue }
                let targetType = targetStat.st_mode & S_IFMT
                if targetType == S_IFDIR {
                    let rel = relativePath(of: resolved, fromRoot: canonicalRoot)
                    candidates.append(RawEntryCandidate(name: entry, path: resolved, relativePath: rel, isDirectory: true))
                } else if targetType == S_IFREG {
                    let rel = relativePath(of: resolved, fromRoot: canonicalRoot)
                    candidates.append(RawEntryCandidate(name: entry, path: resolved, relativePath: rel, isDirectory: false))
                }
            } else if fileType == S_IFDIR {
                let canonicalDir = canonicalPath(for: childPath) ?? childPath
                let rel = relativePath(of: canonicalDir, fromRoot: canonicalRoot)
                candidates.append(RawEntryCandidate(name: entry, path: canonicalDir, relativePath: rel, isDirectory: true))
            } else if fileType == S_IFREG {
                let canonicalFile = canonicalPath(for: childPath) ?? childPath
                let rel = relativePath(of: canonicalFile, fromRoot: canonicalRoot)
                candidates.append(RawEntryCandidate(name: entry, path: canonicalFile, relativePath: rel, isDirectory: false))
            }
        }

        candidates.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            let cmp = lhs.name.localizedStandardCompare(rhs.name)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.path < rhs.path
        }

        var nodes: [WorktreeFileTreeNode] = []
        nodes.reserveCapacity(candidates.count)

        for candidate in candidates {
            guard remainingBudget > 0 else { break }
            remainingBudget -= 1

            let ignored = candidate.name.hasPrefix(".") || visuallyIgnoredNames.contains(candidate.name)
            let directBadge = gitStatusByRelativePath[candidate.relativePath]

            if candidate.isDirectory {
                let children: [WorktreeFileTreeNode]
                if visitedDirs.insert(candidate.path).inserted {
                    children = buildChildren(
                        inDirectory: candidate.path,
                        canonicalRoot: canonicalRoot,
                        gitStatusByRelativePath: gitStatusByRelativePath,
                        ancestorDirsWithChanges: ancestorDirsWithChanges,
                        visitedDirs: &visitedDirs,
                        remainingBudget: &remainingBudget
                    )
                } else {
                    children = []
                }

                let hasChildChanges = children.contains { $0.gitBadge != nil }
                    || ancestorDirsWithChanges.contains(candidate.relativePath)
                let resolvedBadge = directBadge ?? (hasChildChanges ? .containsChanges : nil)

                nodes.append(
                    WorktreeFileTreeNode(
                        displayName: candidate.name,
                        path: candidate.path,
                        relativePath: candidate.relativePath,
                        isDirectory: true,
                        isHiddenOrIgnored: ignored,
                        gitBadge: resolvedBadge,
                        children: children
                    )
                )
            } else {
                nodes.append(
                    WorktreeFileTreeNode(
                        displayName: candidate.name,
                        path: candidate.path,
                        relativePath: candidate.relativePath,
                        isDirectory: false,
                        isHiddenOrIgnored: ignored,
                        gitBadge: directBadge,
                        children: []
                    )
                )
            }
        }

        return nodes
    }

    private static func compact(nodes: [WorktreeFileTreeNode]) -> [WorktreeFileTreeNode] {
        nodes.map { node in
            guard node.isDirectory else { return node }
            let compactedChildren = compact(nodes: node.children)
            if compactedChildren.count == 1, let onlyChild = compactedChildren.first, onlyChild.isDirectory {
                return WorktreeFileTreeNode(
                    displayName: "\(node.displayName) / \(onlyChild.displayName)",
                    path: onlyChild.path,
                    relativePath: onlyChild.relativePath,
                    isDirectory: true,
                    isHiddenOrIgnored: node.isHiddenOrIgnored || onlyChild.isHiddenOrIgnored,
                    gitBadge: preferredBadge(node.gitBadge, onlyChild.gitBadge),
                    children: onlyChild.children
                )
            }
            return WorktreeFileTreeNode(
                displayName: node.displayName,
                path: node.path,
                relativePath: node.relativePath,
                isDirectory: true,
                isHiddenOrIgnored: node.isHiddenOrIgnored,
                gitBadge: node.gitBadge,
                children: compactedChildren
            )
        }
    }

    private static func preferredBadge(
        _ first: WorktreeGitBadge?,
        _ second: WorktreeGitBadge?
    ) -> WorktreeGitBadge? {
        switch (first, second) {
        case let (lhs?, nil): return lhs
        case let (nil, rhs?): return rhs
        case (nil, nil): return nil
        case let (lhs?, rhs?):
            if lhs != .containsChanges { return lhs }
            if rhs != .containsChanges { return rhs }
            return .containsChanges
        }
    }

    public static func flatten(
        nodes: [WorktreeFileTreeNode],
        expandedPaths: Set<String>,
        searchQuery: String = ""
    ) -> [FlattenedFileTreeRow] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows: [FlattenedFileTreeRow] = []

        if trimmed.isEmpty {
            appendFlattened(
                nodes: nodes,
                depth: 0,
                ancestorContinuations: [],
                expandedPaths: expandedPaths,
                forceExpandAll: false,
                into: &rows
            )
            return rows
        }

        let filtered = filterTree(nodes: nodes, query: trimmed)
        appendFlattened(
            nodes: filtered,
            depth: 0,
            ancestorContinuations: [],
            expandedPaths: expandedPaths,
            forceExpandAll: true,
            into: &rows
        )
        return rows
    }

    private static func filterTree(nodes: [WorktreeFileTreeNode], query: String) -> [WorktreeFileTreeNode] {
        var result: [WorktreeFileTreeNode] = []
        for node in nodes {
            let selfMatches = node.displayName.localizedCaseInsensitiveContains(query)
                || node.relativePath.localizedCaseInsensitiveContains(query)

            if node.isDirectory {
                let matchingChildren = filterTree(nodes: node.children, query: query)
                if selfMatches || !matchingChildren.isEmpty {
                    result.append(
                        WorktreeFileTreeNode(
                            displayName: node.displayName,
                            path: node.path,
                            relativePath: node.relativePath,
                            isDirectory: true,
                            isHiddenOrIgnored: node.isHiddenOrIgnored,
                            gitBadge: node.gitBadge,
                            children: matchingChildren.isEmpty && selfMatches ? node.children : matchingChildren
                        )
                    )
                }
            } else if selfMatches {
                result.append(node)
            }
        }
        return result
    }

    private static func appendFlattened(
        nodes: [WorktreeFileTreeNode],
        depth: Int,
        ancestorContinuations: [Bool],
        expandedPaths: Set<String>,
        forceExpandAll: Bool,
        into rows: inout [FlattenedFileTreeRow]
    ) {
        for (index, node) in nodes.enumerated() {
            let hasNextSibling = index < nodes.count - 1
            let isExpanded = node.isDirectory && (forceExpandAll || expandedPaths.contains(node.path))

            rows.append(
                FlattenedFileTreeRow(
                    node: node,
                    depth: depth,
                    isExpanded: isExpanded,
                    ancestorContinuations: ancestorContinuations
                )
            )

            if isExpanded, !node.children.isEmpty {
                appendFlattened(
                    nodes: node.children,
                    depth: depth + 1,
                    ancestorContinuations: ancestorContinuations + [hasNextSibling],
                    expandedPaths: expandedPaths,
                    forceExpandAll: forceExpandAll,
                    into: &rows
                )
            }
        }
    }

    public static func ancestorDirectoryPaths(
        for filePath: String,
        insideRoot rootPath: String,
        nodes: [WorktreeFileTreeNode]
    ) -> Set<String> {
        guard let canonicalTarget = resolveSafePath(filePath, insideRoot: rootPath) else {
            return []
        }
        var result = Set<String>()
        collectAncestorPaths(for: canonicalTarget, in: nodes, into: &result)
        return result
    }

    private static func collectAncestorPaths(
        for canonicalTarget: String,
        in nodes: [WorktreeFileTreeNode],
        into result: inout Set<String>
    ) {
        for node in nodes where node.isDirectory {
            let prefix = node.path.hasSuffix("/") ? node.path : node.path + "/"
            if canonicalTarget.hasPrefix(prefix) {
                result.insert(node.path)
                collectAncestorPaths(for: canonicalTarget, in: node.children, into: &result)
            }
        }
    }

    // MARK: - Sandbox-Enforcing File Mutations

    public static func createFile(
        named rawName: String,
        inDirectory directoryPath: String?,
        worktreeRoot: String
    ) throws -> String {
        let canonicalRoot = try validatedWorktreeRoot(worktreeRoot)
        let baseDir = try resolveSafeDirectory(directoryPath, insideRoot: canonicalRoot)
        let components = try validateNameComponents(rawName, allowNestedPath: true)

        let targetURL = try prepareTargetURL(
            components: components,
            baseDir: baseDir,
            canonicalRoot: canonicalRoot
        )

        guard !entryExistsIncludingSymlink(atPath: targetURL.path) else {
            throw WorktreeFileTreeError.alreadyExists(targetURL.path)
        }

        do {
            try Data().write(to: targetURL, options: .withoutOverwriting)
        } catch {
            throw WorktreeFileTreeError.operationFailed("Could not create file: \(error.localizedDescription)")
        }

        return canonicalPath(for: targetURL.path) ?? targetURL.path
    }

    public static func createFolder(
        named rawName: String,
        inDirectory directoryPath: String?,
        worktreeRoot: String
    ) throws -> String {
        let canonicalRoot = try validatedWorktreeRoot(worktreeRoot)
        let baseDir = try resolveSafeDirectory(directoryPath, insideRoot: canonicalRoot)
        let components = try validateNameComponents(rawName, allowNestedPath: true)

        let targetURL = try prepareTargetURL(
            components: components,
            baseDir: baseDir,
            canonicalRoot: canonicalRoot
        )

        guard !entryExistsIncludingSymlink(atPath: targetURL.path) else {
            throw WorktreeFileTreeError.alreadyExists(targetURL.path)
        }

        do {
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
        } catch {
            throw WorktreeFileTreeError.operationFailed("Could not create folder: \(error.localizedDescription)")
        }

        return canonicalPath(for: targetURL.path) ?? targetURL.path
    }

    public static func renameItem(
        atPath rawPath: String,
        toNewName rawNewName: String,
        worktreeRoot: String
    ) throws -> String {
        let canonicalRoot = try validatedWorktreeRoot(worktreeRoot)
        guard let safeSource = resolveSafePath(rawPath, insideRoot: canonicalRoot) else {
            throw WorktreeFileTreeError.outsideSandbox(rawPath)
        }
        guard safeSource != canonicalRoot else {
            throw WorktreeFileTreeError.cannotModifyRoot
        }

        let relSource = relativePath(of: safeSource, fromRoot: canonicalRoot)
        if let protected = isProtectedRelativePath(relSource) {
            throw WorktreeFileTreeError.protectedPath(protected)
        }

        let components = try validateNameComponents(rawNewName, allowNestedPath: false)
        let newName = components[0]

        let sourceURL = URL(fileURLWithPath: safeSource)
        let sourceName = sourceURL.lastPathComponent
        if sourceName == newName {
            return safeSource
        }

        let destURL = sourceURL.deletingLastPathComponent().appendingPathComponent(newName)
        if sourceName.lowercased() != newName.lowercased(),
           entryExistsIncludingSymlink(atPath: destURL.path)
        {
            throw WorktreeFileTreeError.alreadyExists(destURL.path)
        }

        do {
            try FileManager.default.moveItem(at: sourceURL, to: destURL)
        } catch {
            throw WorktreeFileTreeError.operationFailed("Rename failed: \(error.localizedDescription)")
        }

        return canonicalPath(for: destURL.path) ?? destURL.path
    }

    public static func moveItem(
        fromPath rawSource: String,
        toDirectory rawDestDir: String,
        worktreeRoot: String
    ) throws -> String {
        let canonicalRoot = try validatedWorktreeRoot(worktreeRoot)
        guard let safeSource = resolveSafePath(rawSource, insideRoot: canonicalRoot) else {
            throw WorktreeFileTreeError.outsideSandbox(rawSource)
        }
        guard safeSource != canonicalRoot else {
            throw WorktreeFileTreeError.cannotModifyRoot
        }

        let relSource = relativePath(of: safeSource, fromRoot: canonicalRoot)
        if let protected = isProtectedRelativePath(relSource) {
            throw WorktreeFileTreeError.protectedPath(protected)
        }

        guard let safeDestDir = resolveSafePath(rawDestDir, insideRoot: canonicalRoot) else {
            throw WorktreeFileTreeError.outsideSandbox(rawDestDir)
        }
        guard isDirectory(atPath: safeDestDir) else {
            throw WorktreeFileTreeError.destinationNotDirectory(safeDestDir)
        }

        let relDest = relativePath(of: safeDestDir, fromRoot: canonicalRoot)
        if !relDest.isEmpty, let protected = isProtectedRelativePath(relDest) {
            throw WorktreeFileTreeError.protectedPath(protected)
        }

        if safeDestDir == safeSource || safeDestDir.hasPrefix(safeSource + "/") {
            throw WorktreeFileTreeError.cannotMoveIntoSelfOrDescendant
        }

        let sourceURL = URL(fileURLWithPath: safeSource)
        let rawParentPath = sourceURL.deletingLastPathComponent().path
        let currentParent = canonicalPath(for: rawParentPath) ?? rawParentPath
        if currentParent == safeDestDir {
            return safeSource
        }

        let destURL = URL(fileURLWithPath: safeDestDir).appendingPathComponent(sourceURL.lastPathComponent)
        if entryExistsIncludingSymlink(atPath: destURL.path) {
            throw WorktreeFileTreeError.alreadyExists(destURL.path)
        }

        do {
            try FileManager.default.moveItem(at: sourceURL, to: destURL)
        } catch {
            throw WorktreeFileTreeError.operationFailed("Move failed: \(error.localizedDescription)")
        }

        return canonicalPath(for: destURL.path) ?? destURL.path
    }

    public static func deleteItem(
        atPath rawPath: String,
        worktreeRoot: String
    ) throws {
        let canonicalRoot = try validatedWorktreeRoot(worktreeRoot)
        guard let safeTarget = resolveSafePath(rawPath, insideRoot: canonicalRoot) else {
            throw WorktreeFileTreeError.outsideSandbox(rawPath)
        }
        guard safeTarget != canonicalRoot else {
            throw WorktreeFileTreeError.cannotModifyRoot
        }

        let relTarget = relativePath(of: safeTarget, fromRoot: canonicalRoot)
        if let protected = isProtectedRelativePath(relTarget) {
            throw WorktreeFileTreeError.protectedPath(protected)
        }

        do {
            try FileManager.default.removeItem(atPath: safeTarget)
        } catch {
            throw WorktreeFileTreeError.operationFailed("Delete failed: \(error.localizedDescription)")
        }
    }

    public static func remapOpenTabPath(
        _ openFilePath: String,
        movedFrom oldPath: String,
        to newPath: String
    ) -> String? {
        if openFilePath == oldPath {
            return newPath
        }
        let oldPrefix = oldPath.hasSuffix("/") ? oldPath : oldPath + "/"
        if openFilePath.hasPrefix(oldPrefix) {
            let suffix = openFilePath.dropFirst(oldPrefix.count)
            return newPath.hasSuffix("/") ? "\(newPath)\(suffix)" : "\(newPath)/\(suffix)"
        }
        return nil
    }

    // MARK: - Git Status Mapping

    public static func gitBadges(from status: GitRepoStatus) -> [String: WorktreeGitBadge] {
        var badges: [String: WorktreeGitBadge] = [:]
        for change in status.changes {
            let badge: WorktreeGitBadge
            switch change.status {
            case .modified, .renamed, .conflicted:
                badge = .modified
            case .added:
                badge = .added
            case .untracked:
                badge = .untracked
            case .deleted:
                badge = .deleted
            }
            if let existing = badges[change.path] {
                badges[change.path] = higherPriorityGitBadge(existing, badge)
            } else {
                badges[change.path] = badge
            }
        }
        return badges
    }

    private static func higherPriorityGitBadge(
        _ first: WorktreeGitBadge,
        _ second: WorktreeGitBadge
    ) -> WorktreeGitBadge {
        func rank(_ badge: WorktreeGitBadge) -> Int {
            switch badge {
            case .modified: return 4
            case .added: return 3
            case .deleted: return 2
            case .untracked: return 1
            case .containsChanges: return 0
            }
        }
        return rank(first) >= rank(second) ? first : second
    }

    // MARK: - Private Validation Helpers

    private static func validatedWorktreeRoot(_ rootPath: String) throws -> String {
        guard let canonicalRoot = canonicalPath(for: rootPath),
              isDirectory(atPath: canonicalRoot)
        else {
            throw WorktreeFileTreeError.invalidWorktreeRoot
        }
        return canonicalRoot
    }

    private static func resolveSafeDirectory(
        _ rawDirectoryPath: String?,
        insideRoot canonicalRoot: String
    ) throws -> String {
        guard let rawDirectoryPath, !rawDirectoryPath.isEmpty else {
            return canonicalRoot
        }
        guard let safeDir = resolveSafePath(rawDirectoryPath, insideRoot: canonicalRoot) else {
            throw WorktreeFileTreeError.outsideSandbox(rawDirectoryPath)
        }
        guard isDirectory(atPath: safeDir) else {
            throw WorktreeFileTreeError.destinationNotDirectory(safeDir)
        }
        let rel = relativePath(of: safeDir, fromRoot: canonicalRoot)
        if !rel.isEmpty, let protected = isProtectedRelativePath(rel) {
            throw WorktreeFileTreeError.protectedPath(protected)
        }
        return safeDir
    }

    private static func validateNameComponents(
        _ rawName: String,
        allowNestedPath: Bool
    ) throws -> [String] {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\0"),
              !trimmed.contains("\\"),
              !trimmed.hasPrefix("/"),
              !trimmed.hasSuffix("/")
        else {
            throw WorktreeFileTreeError.invalidName(rawName)
        }

        let rawParts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !rawParts.isEmpty else {
            throw WorktreeFileTreeError.invalidName(rawName)
        }
        if !allowNestedPath && rawParts.count != 1 {
            throw WorktreeFileTreeError.invalidName(rawName)
        }

        for part in rawParts {
            guard !part.isEmpty, part != ".", part != ".." else {
                throw WorktreeFileTreeError.invalidName(rawName)
            }
            if protectedSegmentNamesLowercased.contains(part.lowercased()) {
                throw WorktreeFileTreeError.protectedPath(part)
            }
        }
        return rawParts
    }

    private static func prepareTargetURL(
        components: [String],
        baseDir: String,
        canonicalRoot: String
    ) throws -> URL {
        var currentURL = URL(fileURLWithPath: baseDir)
        if components.count > 1 {
            for intermediate in components.dropLast() {
                currentURL = currentURL.appendingPathComponent(intermediate)
                if entryExistsIncludingSymlink(atPath: currentURL.path) {
                    guard let safeExisting = resolveSafePath(currentURL.path, insideRoot: canonicalRoot) else {
                        throw WorktreeFileTreeError.outsideSandbox(currentURL.path)
                    }
                    guard isDirectory(atPath: safeExisting) else {
                        throw WorktreeFileTreeError.destinationNotDirectory(safeExisting)
                    }
                }
            }
            do {
                try FileManager.default.createDirectory(at: currentURL, withIntermediateDirectories: true)
            } catch {
                throw WorktreeFileTreeError.operationFailed("Could not create parent directory: \(error.localizedDescription)")
            }
            guard let verifiedParent = resolveSafePath(currentURL.path, insideRoot: canonicalRoot) else {
                throw WorktreeFileTreeError.outsideSandbox(currentURL.path)
            }
            currentURL = URL(fileURLWithPath: verifiedParent)
        }
        return currentURL.appendingPathComponent(components[components.count - 1])
    }
}
