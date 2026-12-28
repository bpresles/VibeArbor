import Darwin
import FileProvider
import Foundation

/// Pure-Swift path filter and safe URL resolver shared between `VibeArborCore`,
/// `VibeArborFileProvider`, and unit tests.
public struct FileProviderPathFilter: Sendable {
    private static let excludedSegments: Set<String> = [
        "node_modules",
        ".bun",
        "tmp",
        ".DS_Store",
    ]

    private static let excludedRootPrefixes: Set<String> = [
        "db",
    ]

    private static let excludedSegmentPairs: [(String, String)] = [
        (".git", "objects"),
        (".git", "logs"),
    ]

    /// Returns `true` if `relativePath` should be hidden from the File Provider domain.
    public static func isExcluded(relativePath: String) -> Bool {
        if relativePath.contains("\0") {
            return true
        }
        let normalized = relativePath.replacingOccurrences(of: "\\", with: "/")
        if normalized.hasPrefix("/") {
            return true
        }

        let trimmed = normalized.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty {
            return false
        }

        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) {
            return true
        }

        if let first = components.first, excludedRootPrefixes.contains(first) {
            return true
        }

        for component in components {
            if excludedSegments.contains(component) {
                return true
            }
        }

        if components.count >= 2 {
            for index in 0..<(components.count - 1) {
                let pair = (components[index], components[index + 1])
                if excludedSegmentPairs.contains(where: { $0.0 == pair.0 && $0.1 == pair.1 }) {
                    return true
                }
            }
        }

        return false
    }

    /// Validates `relativePath` (rejecting traversal, null bytes, excluded paths, and symlink escapes)
    /// by resolving symlinks left-to-right and ensuring the canonical URL stays inside one of `allowedRoots`.
    public static func resolveSafeURL(relativePath: String, inside allowedRoots: [URL]) -> URL? {
        guard !allowedRoots.isEmpty,
              let components = validatedComponents(from: relativePath) else {
            return nil
        }

        var firstPassingCandidate: URL?

        for rootURL in allowedRoots {
            guard let resolved = resolveComponents(components, inside: rootURL) else {
                continue
            }
            if entryExistsAtPath(resolved.path) {
                return resolved
            }
            if firstPassingCandidate == nil {
                firstPassingCandidate = resolved
            }
        }

        return firstPassingCandidate
    }

    /// Validates `relativePath` (rejecting traversal, null bytes, and excluded segments), resolves symlinks
    /// left-to-right across all parent directory components verifying they stay inside one of `allowedRoots`,
    /// and appends the final leaf component without dereferencing it. If the leaf is an existing symlink, its
    /// target must also resolve strictly inside the same allowed root; otherwise `nil` is returned.
    public static func resolveSafeParentAndLeafURL(relativePath: String, inside allowedRoots: [URL]) -> URL? {
        guard !allowedRoots.isEmpty,
              let components = validatedComponents(from: relativePath) else {
            return nil
        }

        var firstPassingCandidate: URL?

        for rootURL in allowedRoots {
            guard let resolved = resolveParentAndLeafComponents(components, inside: rootURL) else {
                continue
            }
            if entryExistsAtPath(resolved.path) {
                return resolved
            }
            if firstPassingCandidate == nil {
                firstPassingCandidate = resolved
            }
        }

        return firstPassingCandidate
    }

    /// Validates that a symlink destination relative to `parentURL` resolves strictly inside `allowedRoot`.
    public static func isSymlinkTargetSafe(
        _ destination: String,
        relativeTo parentURL: URL,
        inside allowedRoot: URL,
        depth: Int = 0
    ) -> Bool {
        guard depth < 32,
              !destination.isEmpty,
              !destination.contains("\0") else {
            return false
        }

        let canonicalRoot = allowedRoot.resolvingSymlinksInPath().standardizedFileURL
        let canonicalParent = parentURL.resolvingSymlinksInPath().standardizedFileURL
        guard isPath(canonicalParent, containedInside: canonicalRoot) else {
            return false
        }

        let candidateURL: URL
        if destination.hasPrefix("/") {
            candidateURL = URL(fileURLWithPath: destination, isDirectory: false)
                .resolvingSymlinksInPath()
                .standardizedFileURL
        } else {
            candidateURL = canonicalParent
                .appendingPathComponent(destination, isDirectory: false)
                .standardizedFileURL
        }

        guard isPath(candidateURL, containedInside: canonicalRoot) else {
            return false
        }

        let relativeComponents = relativePathComponents(of: candidateURL, inside: canonicalRoot)
        if relativeComponents.isEmpty {
            return true
        }
        return resolveComponents(relativeComponents, inside: canonicalRoot, depth: depth + 1) != nil
    }

    /// Returns `true` if `candidate` is equal to `root` or strictly nested under `root`.
    public static func isPath(_ candidate: URL, containedInside root: URL) -> Bool {
        isContained(candidate, inside: root)
    }

    /// Copies `sourceURL` to `destinationURL` using APFS copy-on-write `clonefile()` when available,
    /// falling back to `FileManager.default.copyItem` across volumes or unsupported filesystems.
    public static func copyFileWithCloneFallback(from sourceURL: URL, to destinationURL: URL) throws {
        let fileManager = FileManager.default
        let parentDir = destinationURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)

        if fileManager.fileExists(atPath: destinationURL.path) {
            try fileManager.removeItem(at: destinationURL)
        }

        let cloneResult = sourceURL.path.withCString { srcPath in
            destinationURL.path.withCString { dstPath in
                Darwin.clonefile(srcPath, dstPath, 0)
            }
        }

        if cloneResult == 0 {
            return
        }

        try fileManager.copyItem(at: sourceURL, to: destinationURL)
    }

    // MARK: - Symlink Left-to-Right Containment

    private static func validatedComponents(from relativePath: String) -> [String]? {
        guard !relativePath.isEmpty,
              !relativePath.contains("\0"),
              !relativePath.contains("\\"),
              !relativePath.hasPrefix("/"),
              !relativePath.hasPrefix("~") else {
            return nil
        }

        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return nil }

        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty,
              !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            return nil
        }

        let cleanRelativePath = components.joined(separator: "/")
        guard !isExcluded(relativePath: cleanRelativePath) else {
            return nil
        }

        return components
    }

    private static func resolveParentAndLeafComponents(_ components: [String], inside rootURL: URL) -> URL? {
        guard let leaf = components.last else { return nil }
        let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let parentComponents = Array(components.dropLast())

        guard let resolvedParent = resolveComponents(parentComponents, inside: canonicalRoot) else {
            return nil
        }

        let leafURL = resolvedParent.appendingPathComponent(leaf, isDirectory: false)
        var statInfo = stat()
        if lstat(leafURL.path, &statInfo) == 0, (statInfo.st_mode & S_IFMT) == S_IFLNK {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: leafURL.path),
                  isSymlinkTargetSafe(target, relativeTo: resolvedParent, inside: canonicalRoot) else {
                return nil
            }
        }

        return leafURL
    }

    private static func resolveComponents(_ components: [String], inside rootURL: URL, depth: Int = 0) -> URL? {
        guard depth < 32 else { return nil }
        let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL
        var current = canonicalRoot

        for part in components {
            current = current.appendingPathComponent(part, isDirectory: false)

            var statInfo = stat()
            if lstat(current.path, &statInfo) == 0, (statInfo.st_mode & S_IFMT) == S_IFLNK {
                guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current.path) else {
                    return nil
                }
                let linkParent = current.deletingLastPathComponent()
                let nextURL: URL
                if target.hasPrefix("/") {
                    nextURL = URL(fileURLWithPath: target).resolvingSymlinksInPath().standardizedFileURL
                } else {
                    nextURL = linkParent
                        .appendingPathComponent(target)
                        .standardizedFileURL
                }

                guard isContained(nextURL, inside: canonicalRoot) else {
                    return nil
                }

                let targetRelComponents = relativePathComponents(of: nextURL, inside: canonicalRoot)
                guard let resolvedTarget = resolveComponents(
                    targetRelComponents,
                    inside: canonicalRoot,
                    depth: depth + 1
                ) else {
                    return nil
                }
                current = resolvedTarget
            } else {
                current = current.standardizedFileURL
            }

            guard isContained(current, inside: canonicalRoot) else {
                return nil
            }
        }

        return current
    }

    private static func relativePathComponents(of candidate: URL, inside canonicalRoot: URL) -> [String] {
        let rootPath = canonicalRoot.path
        let candidatePath = candidate.path
        if candidatePath == rootPath {
            return []
        }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard candidatePath.hasPrefix(prefix) else {
            return []
        }
        let remainder = String(candidatePath.dropFirst(prefix.count))
        return remainder.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    private static func isContained(_ candidate: URL, inside root: URL) -> Bool {
        let rootPath = root.path
        let candidatePath = candidate.path
        if candidatePath == rootPath {
            return true
        }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return candidatePath.hasPrefix(prefix)
    }

    private static func entryExistsAtPath(_ path: String) -> Bool {
        var statInfo = stat()
        return lstat(path, &statInfo) == 0
    }
}

/// Manages File Provider domain registration and 2.0-second debounced working-set signalling.
public actor FileProviderSyncNotifier {
    public static let domainIdentifierRawValue = "app.vibearbor.workspaces"
    public static let domainDisplayName = "VibeArbor Workspaces"
    public static let domainIdentifier = NSFileProviderDomainIdentifier(rawValue: domainIdentifierRawValue)

    private let debounceNanoseconds: UInt64
    private var pendingSignalTask: Task<Void, Never>?

    public init(debounceNanoseconds: UInt64 = 2_000_000_000) {
        self.debounceNanoseconds = debounceNanoseconds
    }

    deinit {
        pendingSignalTask?.cancel()
    }

    /// Registers `app.vibearbor.workspaces` non-fatally so unsupported hosts or simulators do not crash.
    @discardableResult
    public func registerDomainIfNeeded() async -> (registered: Bool, error: String?) {
        await Self.addDomainNonFatally()
    }

    /// Coalesces rapid workspace filesystem mutations using a 2.0-second debounce before signalling `.workingSet`.
    public func scheduleWorkingSetSignal() {
        pendingSignalTask?.cancel()
        let delay = debounceNanoseconds
        pendingSignalTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.signalWorkingSetNow()
        }
    }

    /// Immediately signals the File Provider working-set enumerator non-fatally.
    public func signalWorkingSetNow() async {
        await Self.signalWorkingSetNonFatally()
    }

    private static func addDomainNonFatally() async -> (registered: Bool, error: String?) {
        await withCheckedContinuation { continuation in
            let domain = NSFileProviderDomain(
                identifier: domainIdentifier,
                displayName: domainDisplayName
            )
            NSFileProviderManager.add(domain) { error in
                if let error {
                    let nsError = error as NSError
                    if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteFileExistsError {
                        continuation.resume(returning: (true, nil))
                    } else {
                        continuation.resume(returning: (false, error.localizedDescription))
                    }
                } else {
                    continuation.resume(returning: (true, nil))
                }
            }
        }
    }

    private static func signalWorkingSetNonFatally() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let domain = NSFileProviderDomain(
                identifier: domainIdentifier,
                displayName: domainDisplayName
            )
            guard let manager = NSFileProviderManager(for: domain) else {
                continuation.resume()
                return
            }
            manager.signalEnumerator(for: .workingSet) { _ in
                continuation.resume()
            }
        }
    }
}
