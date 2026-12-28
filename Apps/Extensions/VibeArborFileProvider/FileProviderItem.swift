import CryptoKit
import FileProvider
import Foundation
import UniformTypeIdentifiers
import VibeArborCore

/// Represents a virtual container or real repository/worktree item exposed through `VibeArborFileProvider`.
final class FileProviderItem: NSObject, NSFileProviderItem, @unchecked Sendable {
    static let reposIdentifier = NSFileProviderItemIdentifier("repos")
    static let worktreesIdentifier = NSFileProviderItemIdentifier("worktrees")

    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let capabilities: NSFileProviderItemCapabilities
    let documentSize: NSNumber?
    let childItemCount: NSNumber?
    let creationDate: Date?
    let contentModificationDate: Date?
    let itemVersion: NSFileProviderItemVersion
    let symlinkTargetPath: String?

    var isUploaded: Bool { true }
    var isUploading: Bool { false }
    var isDownloaded: Bool { true }
    var isDownloading: Bool { false }
    var isMostRecentVersionDownloaded: Bool { true }

    init(
        itemIdentifier: NSFileProviderItemIdentifier,
        parentItemIdentifier: NSFileProviderItemIdentifier,
        filename: String,
        contentType: UTType,
        capabilities: NSFileProviderItemCapabilities,
        documentSize: NSNumber? = nil,
        childItemCount: NSNumber? = nil,
        creationDate: Date? = nil,
        contentModificationDate: Date? = nil,
        itemVersion: NSFileProviderItemVersion,
        symlinkTargetPath: String? = nil
    ) {
        self.itemIdentifier = itemIdentifier
        self.parentItemIdentifier = parentItemIdentifier
        self.filename = filename
        self.contentType = contentType
        self.capabilities = capabilities
        self.documentSize = documentSize
        self.childItemCount = childItemCount
        self.creationDate = creationDate
        self.contentModificationDate = contentModificationDate
        self.itemVersion = itemVersion
        self.symlinkTargetPath = symlinkTargetPath
        super.init()
    }

    static func rootItem() -> FileProviderItem {
        let now = Date()
        let versionData = Data("root-v1".utf8)
        return FileProviderItem(
            itemIdentifier: .rootContainer,
            parentItemIdentifier: .rootContainer,
            filename: "VibeArbor",
            contentType: .folder,
            capabilities: [.allowsReading, .allowsContentEnumerating],
            childItemCount: 2,
            creationDate: now,
            contentModificationDate: now,
            itemVersion: NSFileProviderItemVersion(
                contentVersion: versionData,
                metadataVersion: versionData
            )
        )
    }

    static func virtualContainer(
        identifier: NSFileProviderItemIdentifier,
        directoryURL: URL
    ) -> FileProviderItem {
        let resourceValues = try? directoryURL.resourceValues(forKeys: [
            .creationDateKey,
            .contentModificationDateKey,
        ])
        let created = resourceValues?.creationDate ?? Date()
        let modified = resourceValues?.contentModificationDate ?? created
        let children = (try? FileManager.default.contentsOfDirectory(atPath: directoryURL.path)) ?? []
        let visibleCount = children.filter { name in
            !FileProviderPathFilter.isExcluded(relativePath: "\(identifier.rawValue)/\(name)")
        }.count

        let versionStamp = Int64(modified.timeIntervalSince1970 * 1000)
        let contentVer = Data("\(identifier.rawValue)-\(versionStamp)-\(visibleCount)".utf8.prefix(128))
        let metaVer = Data("\(identifier.rawValue)-\(versionStamp)".utf8.prefix(128))

        return FileProviderItem(
            itemIdentifier: identifier,
            parentItemIdentifier: .rootContainer,
            filename: identifier.rawValue,
            contentType: .folder,
            capabilities: [
                .allowsReading,
                .allowsContentEnumerating,
                .allowsWriting,
                .allowsAddingSubItems,
            ],
            childItemCount: NSNumber(value: visibleCount),
            creationDate: created,
            contentModificationDate: modified,
            itemVersion: NSFileProviderItemVersion(
                contentVersion: contentVer,
                metadataVersion: metaVer
            )
        )
    }

    static func fromDisk(
        url: URL,
        identifier: NSFileProviderItemIdentifier,
        parentIdentifier: NSFileProviderItemIdentifier
    ) -> FileProviderItem? {
        var statInfo = stat()
        guard lstat(url.path, &statInfo) == 0 else {
            return nil
        }

        let isSymlink = (statInfo.st_mode & S_IFMT) == S_IFLNK
        let isDirectory = !isSymlink && ((statInfo.st_mode & S_IFMT) == S_IFDIR)
        let fileSize = Int64(statInfo.st_size)

        let resourceValues = try? url.resourceValues(forKeys: [
            .creationDateKey,
            .contentModificationDateKey,
        ])
        let created = resourceValues?.creationDate ?? Date(timeIntervalSince1970: TimeInterval(statInfo.st_mtimespec.tv_sec))
        let modified = resourceValues?.contentModificationDate ?? Date(timeIntervalSince1970: TimeInterval(statInfo.st_mtimespec.tv_sec))
        let filename = url.lastPathComponent

        let contentType: UTType
        let capabilities: NSFileProviderItemCapabilities
        let documentSize: NSNumber?
        let childItemCount: NSNumber?
        let symlinkTarget: String?

        if isSymlink {
            contentType = .symbolicLink
            capabilities = [.allowsReading, .allowsRenaming, .allowsReparenting, .allowsDeleting]
            documentSize = nil
            childItemCount = nil
            symlinkTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
        } else if isDirectory {
            contentType = .folder
            capabilities = [
                .allowsReading,
                .allowsContentEnumerating,
                .allowsWriting,
                .allowsAddingSubItems,
                .allowsReparenting,
                .allowsRenaming,
                .allowsDeleting,
            ]
            documentSize = nil
            let rawChildren = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            let visibleCount = rawChildren.filter { childName in
                !FileProviderPathFilter.isExcluded(relativePath: "\(identifier.rawValue)/\(childName)")
            }.count
            childItemCount = NSNumber(value: visibleCount)
            symlinkTarget = nil
        } else {
            contentType = Self.resolvedUTType(for: url)
            capabilities = [
                .allowsReading,
                .allowsWriting,
                .allowsReparenting,
                .allowsRenaming,
                .allowsDeleting,
            ]
            documentSize = NSNumber(value: fileSize)
            childItemCount = nil
            symlinkTarget = nil
        }

        let modMillis = Int64(modified.timeIntervalSince1970 * 1000)
        let contentVer = hashedVersionData("\(modMillis)-\(fileSize)-\(isDirectory ? "d" : "f")")
        let metaVer = hashedVersionData("\(parentIdentifier.rawValue)/\(filename)-\(modMillis)")

        return FileProviderItem(
            itemIdentifier: identifier,
            parentItemIdentifier: parentIdentifier,
            filename: filename,
            contentType: contentType,
            capabilities: capabilities,
            documentSize: documentSize,
            childItemCount: childItemCount,
            creationDate: created,
            contentModificationDate: modified,
            itemVersion: NSFileProviderItemVersion(
                contentVersion: contentVer,
                metadataVersion: metaVer
            ),
            symlinkTargetPath: symlinkTarget
        )
    }

    private static func resolvedUTType(for url: URL) -> UTType {
        let ext = url.pathExtension
        guard !ext.isEmpty, let inferred = UTType(filenameExtension: ext) else {
            return .data
        }
        return inferred
    }

    private static func hashedVersionData(_ input: String) -> Data {
        let digest = SHA256.hash(data: Data(input.utf8))
        return Data(digest) // 32 bytes (strictly within the 128-byte NSFileProviderItemVersion limit)
    }
}

/// Shared path resolution helper ensuring every File Provider identifier stays inside `repos` or `worktrees`.
enum FileProviderPathResolver {
    static func scopedRootAndSubpath(
        for rawIdentifier: String,
        layout: AppGroupContainer.LayoutURLs
    ) -> (rootURL: URL, subpath: String)? {
        if rawIdentifier.hasPrefix("repos/") {
            let subpath = String(rawIdentifier.dropFirst("repos/".count))
            guard !subpath.isEmpty else { return nil }
            return (layout.repos, subpath)
        }
        if rawIdentifier.hasPrefix("worktrees/") {
            let subpath = String(rawIdentifier.dropFirst("worktrees/".count))
            guard !subpath.isEmpty else { return nil }
            return (layout.worktrees, subpath)
        }
        return nil
    }

    static func resolveExistingItem(
        identifier: NSFileProviderItemIdentifier,
        layout: AppGroupContainer.LayoutURLs
    ) -> (url: URL, parentIdentifier: NSFileProviderItemIdentifier)? {
        let raw = identifier.rawValue
        if raw == "repos" || raw == "worktrees" {
            let rootURL = (raw == "repos" ? layout.repos : layout.worktrees)
                .resolvingSymlinksInPath()
                .standardizedFileURL
            var statInfo = stat()
            guard lstat(rootURL.path, &statInfo) == 0 else {
                return nil
            }
            return (rootURL, .rootContainer)
        }

        guard let scoped = scopedRootAndSubpath(for: raw, layout: layout),
              !FileProviderPathFilter.isExcluded(relativePath: raw),
              let safeURL = FileProviderPathFilter.resolveSafeParentAndLeafURL(
                  relativePath: scoped.subpath,
                  inside: [scoped.rootURL]
              ) else {
            return nil
        }

        var statInfo = stat()
        guard lstat(safeURL.path, &statInfo) == 0 else {
            return nil
        }

        let parentIdentifier: NSFileProviderItemIdentifier
        if let lastSlash = raw.lastIndex(of: "/") {
            parentIdentifier = NSFileProviderItemIdentifier(String(raw[..<lastSlash]))
        } else {
            parentIdentifier = .rootContainer
        }

        return (safeURL, parentIdentifier)
    }

    static func resolveChildPath(
        parentIdentifier: NSFileProviderItemIdentifier,
        filename: String,
        layout: AppGroupContainer.LayoutURLs
    ) -> (relativePath: String, url: URL)? {
        guard !filename.isEmpty,
              filename != ".",
              filename != "..",
              !filename.contains("/"),
              !filename.contains("\\"),
              !filename.contains("\0") else {
            return nil
        }

        let parentRaw = parentIdentifier.rawValue
        guard parentRaw == "repos" || parentRaw == "worktrees" || parentRaw.hasPrefix("repos/") || parentRaw.hasPrefix("worktrees/") else {
            return nil
        }

        let relativePath = "\(parentRaw)/\(filename)"
        guard let scoped = scopedRootAndSubpath(for: relativePath, layout: layout),
              !FileProviderPathFilter.isExcluded(relativePath: relativePath),
              let safeURL = FileProviderPathFilter.resolveSafeParentAndLeafURL(
                  relativePath: scoped.subpath,
                  inside: [scoped.rootURL]
              ) else {
            return nil
        }
        return (relativePath, safeURL)
    }
}
