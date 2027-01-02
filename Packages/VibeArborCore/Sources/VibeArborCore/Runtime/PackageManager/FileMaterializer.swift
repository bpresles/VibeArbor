import Darwin
import Foundation

/// Statistics recorded while materializing a package directory or link tree.
public struct MaterializationStats: Sendable, Equatable {
    public var clonedFiles: Int
    public var copiedFiles: Int
    public var symlinksCreated: Int
    public var usedPlainCopyFallback: Bool

    public init(
        clonedFiles: Int = 0,
        copiedFiles: Int = 0,
        symlinksCreated: Int = 0,
        usedPlainCopyFallback: Bool = false
    ) {
        self.clonedFiles = clonedFiles
        self.copiedFiles = copiedFiles
        self.symlinksCreated = symlinksCreated
        self.usedPlainCopyFallback = usedPlainCopyFallback
    }
}

/// Errors thrown by `FileMaterializer` on symlink confinement violations or I/O failures.
public enum FileMaterializerError: Error, LocalizedError, Sendable, Equatable {
    case symlinkEscapesConfinement(link: String, target: String, root: String)
    case invalidPath(String)
    case posixError(code: Int32, path: String)

    public var errorDescription: String? {
        switch self {
        case let .symlinkEscapesConfinement(link, target, root):
            return "Symlink '\(link)' -> '\(target)' escapes confinement root '\(root)'."
        case let .invalidPath(path):
            return "Invalid filesystem path '\(path)'."
        case let .posixError(code, path):
            let msg = String(cString: strerror(code))
            return "Filesystem error (\(code): \(msg)) at '\(path)'."
        }
    }
}

/// Volume-aware filesystem materializer using APFS copy-on-write `clonefile(2)` when available,
/// atomic `copyfile(3)` fallback across volumes/filesystems, and strict symlink confinement.
public struct FileMaterializer: Sendable {
    public let forcePlainCopyFallback: Bool

    public init(forcePlainCopyFallback: Bool = false) {
        self.forcePlainCopyFallback = forcePlainCopyFallback
    }

    // MARK: - Volume & Symlink Capability Detection

    /// Returns available unprivileged disk space in bytes on the volume containing `url`
    /// (or its closest existing ancestor).
    public func availableDiskSpaceBytes(at url: URL) -> UInt64? {
        guard let existingPath = closestExistingPath(for: url.path) ?? closestExistingDirectory(for: url.path) else {
            return nil
        }
        var fs = statfs()
        guard statfs(existingPath, &fs) == 0 else {
            return nil
        }
        let (bytes, overflow) = UInt64(fs.f_bavail).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
        return overflow ? UInt64.max : bytes
    }

    /// Returns `true` when `srcDir` and `dstDir` reside on the same APFS volume (`st_dev` + `f_fstypename == "apfs"`).
    public func canUseClonefile(from srcDir: URL, to dstDir: URL) -> Bool {
        if forcePlainCopyFallback {
            return false
        }
        guard let srcExisting = closestExistingPath(for: srcDir.path),
              let dstExisting = closestExistingPath(for: dstDir.path)
        else {
            return false
        }

        var srcStat = stat()
        var dstStat = stat()
        guard stat(srcExisting, &srcStat) == 0, stat(dstExisting, &dstStat) == 0 else {
            return false
        }
        guard srcStat.st_dev == dstStat.st_dev else {
            return false
        }

        var srcFs = statfs()
        var dstFs = statfs()
        guard statfs(srcExisting, &srcFs) == 0, statfs(dstExisting, &dstFs) == 0 else {
            return false
        }
        let srcFSType = filesystemTypeName(from: srcFs)
        let dstFSType = filesystemTypeName(from: dstFs)
        guard srcFSType == "apfs" && dstFSType == "apfs" else {
            return false
        }

        // FileProvider / read-only mounts do not support CoW clonefile reliably.
        if (dstFs.f_flags & UInt32(MNT_RDONLY)) != 0 {
            return false
        }
        return true
    }

    /// Probes whether relative symbolic links can be created in `dir` (or its closest existing ancestor).
    public func canCreateRelativeSymlinks(in dir: URL) -> Bool {
        guard let existingDir = closestExistingDirectory(for: dir.path) else {
            return false
        }
        var fs = statfs()
        if statfs(existingDir, &fs) == 0 {
            let fsName = filesystemTypeName(from: fs).lowercased()
            if fsName == "msdos" || fsName == "exfat" || fsName == "fat32" || fsName.contains("fileprovider") {
                return false
            }
            if (fs.f_flags & UInt32(MNT_RDONLY)) != 0 {
                return false
            }
        }

        let probePath = (existingDir as NSString).appendingPathComponent(".vibearbor-symlink-probe-\(UUID().uuidString)")
        let rc = Darwin.symlink(".", probePath)
        if rc == 0 {
            Darwin.unlink(probePath)
            return true
        }
        return false
    }

    // MARK: - Directory Materialization

    /// Materializes `srcURL` into `destURL`, validating any symlinks against `confinementRoot` (defaults to `destURL`).
    @discardableResult
    public func materializeDirectory(
        from srcURL: URL,
        to destURL: URL,
        confinementRoot: URL? = nil
    ) throws -> MaterializationStats {
        if let available = availableDiskSpaceBytes(at: destURL), available < 4_096 {
            throw FileMaterializerError.posixError(code: ENOSPC, path: destURL.path)
        }
        let fm = FileManager.default
        let effectiveRoot = confinementRoot ?? destURL

        var dstSt = stat()
        if lstat(destURL.path, &dstSt) == 0 || fm.fileExists(atPath: destURL.path) {
            try fm.removeItem(at: destURL)
        }
        try fm.createDirectory(at: destURL, withIntermediateDirectories: true)

        let allowClone = !forcePlainCopyFallback && canUseClonefile(from: srcURL, to: destURL)
        var stats = MaterializationStats(usedPlainCopyFallback: !allowClone)
        var createdSymlinks: [(url: URL, target: String)] = []

        let srcPath = srcURL.resolvingSymlinksInPath().path
        guard let enumerator = fm.enumerator(atPath: srcPath) else {
            return stats
        }

        do {
            while let relPath = enumerator.nextObject() as? String {
                if relPath == ".vibearbor-complete" { continue }

                let srcItemPath = (srcPath as NSString).appendingPathComponent(relPath)
                let dstItemURL = destURL.appendingPathComponent(relPath)

                var st = stat()
                guard lstat(srcItemPath, &st) == 0 else { continue }
                let fileType = st.st_mode & S_IFMT

                if fileType == S_IFDIR {
                    try fm.createDirectory(at: dstItemURL, withIntermediateDirectories: true)
                } else if fileType == S_IFLNK {
                    let parent = dstItemURL.deletingLastPathComponent()
                    if !fm.fileExists(atPath: parent.path) {
                        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                    }
                    let target = try readSymbolicLinkTarget(atPath: srcItemPath)
                    try validateSymlinkTarget(target, at: dstItemURL, confinementRoot: effectiveRoot)
                    try fm.createSymbolicLink(atPath: dstItemURL.path, withDestinationPath: target)
                    createdSymlinks.append((url: dstItemURL, target: target))
                    stats.symlinksCreated += 1
                } else {
                    let parent = dstItemURL.deletingLastPathComponent()
                    if !fm.fileExists(atPath: parent.path) {
                        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                    }

                    if allowClone {
                        let rc = Darwin.clonefile(srcItemPath, dstItemURL.path, UInt32(CLONE_NOFOLLOW))
                        if rc == 0 {
                            stats.clonedFiles += 1
                            continue
                        }
                        let err = errno
                        if err == EXDEV || err == ENOTSUP || err == EPERM || err == EROFS {
                            stats.usedPlainCopyFallback = true
                            try atomicCopyFile(from: srcItemPath, to: dstItemURL.path)
                            stats.copiedFiles += 1
                        } else {
                            throw FileMaterializerError.posixError(code: err, path: dstItemURL.path)
                        }
                    } else {
                        stats.usedPlainCopyFallback = true
                        try atomicCopyFile(from: srcItemPath, to: dstItemURL.path)
                        stats.copiedFiles += 1
                    }
                }
            }

            // Second-pass validation after all symlinks exist on disk to prevent multi-symlink chain escapes.
            for entry in createdSymlinks {
                try validateSymlinkTarget(entry.target, at: entry.url, confinementRoot: effectiveRoot)
            }
        } catch {
            try? fm.removeItem(at: destURL)
            throw error
        }

        return stats
    }

    // MARK: - Symlink Confinement

    /// Validates that a symlink at `linkURL` with `target` stays strictly inside `confinementRoot`.
    /// Checks both lexical relative resolution and canonicalized path resolution (`SandboxPolicy.normalize`).
    public func validateSymlinkTarget(
        _ target: String,
        at linkURL: URL,
        confinementRoot: URL
    ) throws {
        guard !target.isEmpty,
              !target.contains("\0"),
              !target.hasPrefix("/")
        else {
            throw FileMaterializerError.symlinkEscapesConfinement(
                link: linkURL.path,
                target: target,
                root: confinementRoot.path
            )
        }

        let normalizedRoot: String
        let normalizedParent: String
        do {
            normalizedRoot = try SandboxPolicy.normalize(confinementRoot.path)
            normalizedParent = try SandboxPolicy.normalize(linkURL.deletingLastPathComponent().path)
        } catch {
            throw FileMaterializerError.symlinkEscapesConfinement(
                link: linkURL.path,
                target: target,
                root: confinementRoot.path
            )
        }

        guard isInside(path: normalizedParent, root: normalizedRoot) else {
            throw FileMaterializerError.symlinkEscapesConfinement(
                link: linkURL.path,
                target: target,
                root: normalizedRoot
            )
        }

        let rawCandidate = (normalizedParent as NSString).appendingPathComponent(target)
        let lexicalCandidate = lexicallyNormalize(rawCandidate)
        guard isInside(path: lexicalCandidate, root: normalizedRoot) else {
            throw FileMaterializerError.symlinkEscapesConfinement(
                link: linkURL.path,
                target: target,
                root: normalizedRoot
            )
        }

        let canonicalCandidate: String
        do {
            canonicalCandidate = try SandboxPolicy.normalize(rawCandidate)
        } catch {
            throw FileMaterializerError.symlinkEscapesConfinement(
                link: linkURL.path,
                target: target,
                root: normalizedRoot
            )
        }

        guard isInside(path: canonicalCandidate, root: normalizedRoot) else {
            throw FileMaterializerError.symlinkEscapesConfinement(
                link: linkURL.path,
                target: target,
                root: normalizedRoot
            )
        }
    }

    /// Creates a relative symbolic link at `linkURL` pointing to `targetURL`, enforcing confinement inside `confinementRoot`.
    public func createConfinedSymlink(
        at linkURL: URL,
        to targetURL: URL,
        confinementRoot: URL
    ) throws {
        let normalizedRoot = try SandboxPolicy.normalize(confinementRoot.path)
        let normalizedLinkParent = try SandboxPolicy.normalize(linkURL.deletingLastPathComponent().path)
        let normalizedTarget = try SandboxPolicy.normalize(targetURL.path)

        guard isInside(path: normalizedLinkParent, root: normalizedRoot),
              isInside(path: normalizedTarget, root: normalizedRoot)
        else {
            throw FileMaterializerError.symlinkEscapesConfinement(
                link: linkURL.path,
                target: targetURL.path,
                root: normalizedRoot
            )
        }

        let relTarget = Self.relativePath(
            from: URL(fileURLWithPath: normalizedLinkParent, isDirectory: true),
            to: URL(fileURLWithPath: normalizedTarget, isDirectory: false)
        )
        try validateSymlinkTarget(relTarget, at: linkURL, confinementRoot: URL(fileURLWithPath: normalizedRoot, isDirectory: true))

        let fm = FileManager.default
        let parentDir = linkURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parentDir.path) {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }
        var existingStat = stat()
        if lstat(linkURL.path, &existingStat) == 0 || fm.fileExists(atPath: linkURL.path) {
            try fm.removeItem(at: linkURL)
        }
        try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: relTarget)
    }

    /// Computes a relative path from `baseDir` to `target` without `/private` prefix rewriting.
    public static func relativePath(from baseDir: URL, to target: URL) -> String {
        let baseComponents = lexicallyNormalizeComponents(baseDir.path)
        let targetComponents = lexicallyNormalizeComponents(target.path)
        var common = 0
        while common < baseComponents.count
            && common < targetComponents.count
            && baseComponents[common] == targetComponents[common]
        {
            common += 1
        }
        let ups = Array(repeating: "..", count: baseComponents.count - common)
        let downs = targetComponents[common...]
        let joined = (ups + downs).joined(separator: "/")
        return joined.isEmpty ? "." : joined
    }

    private static func lexicallyNormalizeComponents(_ path: String) -> [String] {
        var parts: [String] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." {
                if !parts.isEmpty {
                    parts.removeLast()
                }
            } else {
                parts.append(String(component))
            }
        }
        return parts
    }

    // MARK: - Private Helpers

    private func atomicCopyFile(from srcPath: String, to dstPath: String) throws {
        let dstURL = URL(fileURLWithPath: dstPath)
        let tempPath = dstURL.deletingLastPathComponent()
            .appendingPathComponent(".vibearbor-copy-\(UUID().uuidString)")
            .path
        defer {
            Darwin.unlink(tempPath)
        }

        let rc = copyfile(srcPath, tempPath, nil, copyfile_flags_t(COPYFILE_DATA))
        if rc != 0 {
            let err = errno
            // Fallback to FileManager.copyItem if copyfile(3) is rejected on a special mount.
            if err == ENOTSUP || err == EPERM {
                try FileManager.default.copyItem(atPath: srcPath, toPath: tempPath)
            } else {
                throw FileMaterializerError.posixError(code: err, path: dstPath)
            }
        }

        if Darwin.rename(tempPath, dstPath) != 0 {
            throw FileMaterializerError.posixError(code: errno, path: dstPath)
        }
    }

    private func readSymbolicLinkTarget(atPath path: String) throws -> String {
        var bufferSize = Int(PATH_MAX)
        while true {
            var buffer = [CChar](repeating: 0, count: bufferSize)
            let len = Darwin.readlink(path, &buffer, buffer.count)
            if len < 0 {
                throw FileMaterializerError.posixError(code: errno, path: path)
            }
            if len < buffer.count {
                let bytes = buffer[0..<len].map { UInt8(bitPattern: $0) }
                return String(decoding: bytes, as: UTF8.self)
            }
            bufferSize *= 2
        }
    }

    private func closestExistingPath(for rawPath: String) -> String? {
        var current = (rawPath as NSString).standardizingPath
        var st = stat()
        while !current.isEmpty {
            if stat(current, &st) == 0 {
                return current
            }
            if current == "/" { break }
            current = (current as NSString).deletingLastPathComponent
        }
        return nil
    }

    private func closestExistingDirectory(for rawPath: String) -> String? {
        var current = (rawPath as NSString).standardizingPath
        var isDir: ObjCBool = false
        while !current.isEmpty {
            if FileManager.default.fileExists(atPath: current, isDirectory: &isDir), isDir.boolValue {
                return current
            }
            if current == "/" { break }
            current = (current as NSString).deletingLastPathComponent
        }
        return nil
    }

    private func filesystemTypeName(from fs: statfs) -> String {
        withUnsafeBytes(of: fs.f_fstypename) { rawPtr in
            guard let base = rawPtr.baseAddress?.assumingMemoryBound(to: CChar.self) else {
                return ""
            }
            return String(cString: base)
        }
    }

    private func lexicallyNormalize(_ path: String) -> String {
        var parts: [String] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." {
                if !parts.isEmpty {
                    parts.removeLast()
                }
            } else {
                parts.append(String(component))
            }
        }
        return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
    }

    private func isInside(path: String, root: String) -> Bool {
        if root == "/" {
            return path.hasPrefix("/")
        }
        return path == root || path.hasPrefix(root + "/")
    }
}
