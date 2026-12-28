import Darwin
import FileProvider
import Foundation
import UniformTypeIdentifiers
import VibeArborCore

/// `NSFileProviderReplicatedExtension` exposing `VibeArborInternal.noindex/{repos,worktrees}`
/// to the iPadOS Files app while filtering build/runtime caches and preventing path escapes.
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, @unchecked Sendable {
    private let domain: NSFileProviderDomain
    private let container: AppGroupContainer
    private let layout: AppGroupContainer.LayoutURLs
    private let lock = NSLock()
    private var isInvalidated = false

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        let appGroup = AppGroupContainer()
        self.container = appGroup
        self.layout = (try? appGroup.prepareDirectoryLayout()) ?? appGroup.layoutURLs()
        super.init()
    }

    func invalidate() {
        lock.lock()
        isInvalidated = true
        lock.unlock()
    }

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        guard !checkInvalidated() else {
            completionHandler(nil, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            return progress
        }

        if identifier == .rootContainer {
            progress.completedUnitCount = 1
            completionHandler(FileProviderItem.rootItem(), nil)
            return progress
        }

        if identifier == FileProviderItem.reposIdentifier {
            try? FileManager.default.createDirectory(at: layout.repos, withIntermediateDirectories: true)
            let item = FileProviderItem.virtualContainer(
                identifier: FileProviderItem.reposIdentifier,
                directoryURL: layout.repos
            )
            progress.completedUnitCount = 1
            completionHandler(item, nil)
            return progress
        }

        if identifier == FileProviderItem.worktreesIdentifier {
            try? FileManager.default.createDirectory(at: layout.worktrees, withIntermediateDirectories: true)
            let item = FileProviderItem.virtualContainer(
                identifier: FileProviderItem.worktreesIdentifier,
                directoryURL: layout.worktrees
            )
            progress.completedUnitCount = 1
            completionHandler(item, nil)
            return progress
        }

        guard let resolved = FileProviderPathResolver.resolveExistingItem(
            identifier: identifier,
            layout: layout
        ),
              let item = FileProviderItem.fromDisk(
                  url: resolved.url,
                  identifier: identifier,
                  parentIdentifier: resolved.parentIdentifier
              ) else {
            completionHandler(nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier))
            return progress
        }

        progress.completedUnitCount = 1
        completionHandler(item, nil)
        return progress
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        guard !checkInvalidated() else {
            completionHandler(nil, nil, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            return progress
        }

        guard itemIdentifier != .rootContainer,
              itemIdentifier != FileProviderItem.reposIdentifier,
              itemIdentifier != FileProviderItem.worktreesIdentifier,
              let resolved = FileProviderPathResolver.resolveExistingItem(
                  identifier: itemIdentifier,
                  layout: layout
              ),
              let item = FileProviderItem.fromDisk(
                  url: resolved.url,
                  identifier: itemIdentifier,
                  parentIdentifier: resolved.parentIdentifier
              ) else {
            completionHandler(nil, nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier))
            return progress
        }

        var statInfo = stat()
        guard lstat(resolved.url.path, &statInfo) == 0 else {
            completionHandler(nil, nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier))
            return progress
        }

        let fileType = statInfo.st_mode & S_IFMT
        if fileType == S_IFLNK {
            completionHandler(nil, nil, NSFileProviderError(.excludedFromSync))
            return progress
        }

        guard fileType == S_IFREG else {
            completionHandler(nil, nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier))
            return progress
        }

        guard let scoped = FileProviderPathResolver.scopedRootAndSubpath(
            for: itemIdentifier.rawValue,
            layout: layout
        ) else {
            completionHandler(nil, nil, NSError.fileProviderErrorForNonExistentItem(withIdentifier: itemIdentifier))
            return progress
        }

        let canonicalRoot = scoped.rootURL.resolvingSymlinksInPath().standardizedFileURL
        let canonicalItem = resolved.url.resolvingSymlinksInPath().standardizedFileURL
        guard FileProviderPathFilter.isPath(canonicalItem, containedInside: canonicalRoot) else {
            completionHandler(nil, nil, NSFileProviderError(.excludedFromSync))
            return progress
        }

        do {
            let tempRoot = (try? NSFileProviderManager(for: domain)?.temporaryDirectoryURL())
                ?? FileManager.default.temporaryDirectory
            try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

            let stagedURL = tempRoot.appendingPathComponent(
                "\(UUID().uuidString)-\(resolved.url.lastPathComponent)",
                isDirectory: false
            )
            try FileProviderPathFilter.copyFileWithCloneFallback(from: resolved.url, to: stagedURL)
            progress.completedUnitCount = 1
            completionHandler(stagedURL, item, nil)
        } catch {
            completionHandler(nil, nil, Self.mapFileProviderError(error))
        }

        return progress
    }

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        guard !checkInvalidated() else {
            completionHandler(nil, [], false, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            return progress
        }

        let parentID = itemTemplate.parentItemIdentifier
        let filename = itemTemplate.filename
        let rawCandidate = "\(parentID.rawValue)/\(filename)"

        if FileProviderPathFilter.isExcluded(relativePath: rawCandidate) {
            completionHandler(nil, [], false, NSFileProviderError(.excludedFromSync))
            return progress
        }

        guard let target = FileProviderPathResolver.resolveChildPath(
            parentIdentifier: parentID,
            filename: filename,
            layout: layout
        ) else {
            completionHandler(nil, [], false, NSError.fileProviderErrorForNonExistentItem(withIdentifier: parentID))
            return progress
        }

        let targetIdentifier = NSFileProviderItemIdentifier(target.relativePath)

        var existingStat = stat()
        if lstat(target.url.path, &existingStat) == 0 {
            if options.contains(.mayAlreadyExist),
               let existingItem = FileProviderItem.fromDisk(
                   url: target.url,
                   identifier: targetIdentifier,
                   parentIdentifier: parentID
               ) {
                progress.completedUnitCount = 1
                completionHandler(existingItem, [], false, nil)
                return progress
            }

            if let existingItem = FileProviderItem.fromDisk(
                url: target.url,
                identifier: targetIdentifier,
                parentIdentifier: parentID
            ) {
                completionHandler(nil, [], false, NSError.fileProviderErrorForCollision(with: existingItem))
            } else {
                completionHandler(nil, [], false, NSFileProviderError(.filenameCollision))
            }
            return progress
        }

        let itemType = itemTemplate.contentType ?? .data
        let requestedSymlinkTarget = itemTemplate.symlinkTargetPath ?? nil
        let isSymlinkCreation = itemType.conforms(to: .symbolicLink) || requestedSymlinkTarget != nil

        if isSymlinkCreation {
            guard let symlinkTarget = requestedSymlinkTarget,
                  let scoped = FileProviderPathResolver.scopedRootAndSubpath(
                      for: target.relativePath,
                      layout: layout
                  ),
                  FileProviderPathFilter.isSymlinkTargetSafe(
                      symlinkTarget,
                      relativeTo: target.url.deletingLastPathComponent(),
                      inside: scoped.rootURL
                  ) else {
                completionHandler(nil, [], false, NSFileProviderError(.excludedFromSync))
                return progress
            }

            do {
                try FileManager.default.createDirectory(
                    at: target.url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try FileManager.default.createSymbolicLink(
                    atPath: target.url.path,
                    withDestinationPath: symlinkTarget
                )

                guard let createdItem = FileProviderItem.fromDisk(
                    url: target.url,
                    identifier: targetIdentifier,
                    parentIdentifier: parentID
                ) else {
                    completionHandler(nil, [], false, NSFileProviderError(.cannotSynchronize))
                    return progress
                }

                progress.completedUnitCount = 1
                completionHandler(createdItem, [], false, nil)
            } catch {
                completionHandler(nil, [], false, Self.mapFileProviderError(error))
            }
            return progress
        }

        do {
            try FileManager.default.createDirectory(
                at: target.url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            if itemType.conforms(to: .folder) {
                try FileManager.default.createDirectory(at: target.url, withIntermediateDirectories: false)
            } else if let contentsURL = url {
                try FileProviderPathFilter.copyFileWithCloneFallback(from: contentsURL, to: target.url)
            } else {
                FileManager.default.createFile(atPath: target.url.path, contents: Data())
            }

            try applyDateAttributes(from: itemTemplate, fields: fields, to: target.url)

            guard let createdItem = FileProviderItem.fromDisk(
                url: target.url,
                identifier: targetIdentifier,
                parentIdentifier: parentID
            ) else {
                completionHandler(nil, [], false, NSFileProviderError(.cannotSynchronize))
                return progress
            }

            progress.completedUnitCount = 1
            completionHandler(createdItem, [], false, nil)
        } catch {
            completionHandler(nil, [], false, Self.mapFileProviderError(error))
        }

        return progress
    }

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        guard !checkInvalidated() else {
            completionHandler(nil, [], false, NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            return progress
        }

        let currentID = item.itemIdentifier
        guard currentID != .rootContainer,
              currentID != FileProviderItem.reposIdentifier,
              currentID != FileProviderItem.worktreesIdentifier,
              let resolvedCurrent = FileProviderPathResolver.resolveExistingItem(
                  identifier: currentID,
                  layout: layout
              ) else {
            completionHandler(nil, [], false, NSError.fileProviderErrorForNonExistentItem(withIdentifier: currentID))
            return progress
        }

        var activeURL = resolvedCurrent.url
        var activeID = currentID
        var activeParentID = resolvedCurrent.parentIdentifier

        do {
            if changedFields.contains(.filename) || changedFields.contains(.parentItemIdentifier) {
                let targetParentID = item.parentItemIdentifier
                let targetFilename = item.filename
                let rawCandidate = "\(targetParentID.rawValue)/\(targetFilename)"

                if FileProviderPathFilter.isExcluded(relativePath: rawCandidate) {
                    completionHandler(nil, [], false, NSFileProviderError(.excludedFromSync))
                    return progress
                }

                guard let destination = FileProviderPathResolver.resolveChildPath(
                    parentIdentifier: targetParentID,
                    filename: targetFilename,
                    layout: layout
                ) else {
                    completionHandler(
                        nil,
                        [],
                        false,
                        NSError.fileProviderErrorForNonExistentItem(withIdentifier: targetParentID)
                    )
                    return progress
                }

                if destination.url.standardizedFileURL != activeURL.standardizedFileURL {
                    let destID = NSFileProviderItemIdentifier(destination.relativePath)
                    var destStat = stat()
                    if lstat(destination.url.path, &destStat) == 0 {
                        if let colliding = FileProviderItem.fromDisk(
                            url: destination.url,
                            identifier: destID,
                            parentIdentifier: targetParentID
                        ) {
                            completionHandler(nil, [], false, NSError.fileProviderErrorForCollision(with: colliding))
                        } else {
                            completionHandler(nil, [], false, NSFileProviderError(.filenameCollision))
                        }
                        return progress
                    }

                    try FileManager.default.createDirectory(
                        at: destination.url.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try FileManager.default.moveItem(at: activeURL, to: destination.url)
                    activeURL = destination.url
                    activeID = destID
                    activeParentID = targetParentID
                }
            }

            if changedFields.contains(.contents), let newContents {
                var activeStat = stat()
                if lstat(activeURL.path, &activeStat) == 0,
                   (activeStat.st_mode & S_IFMT) == S_IFLNK {
                    completionHandler(nil, [], false, NSFileProviderError(.excludedFromSync))
                    return progress
                }
                try FileProviderPathFilter.copyFileWithCloneFallback(from: newContents, to: activeURL)
            }

            try applyDateAttributes(from: item, fields: changedFields, to: activeURL)

            guard let updatedItem = FileProviderItem.fromDisk(
                url: activeURL,
                identifier: activeID,
                parentIdentifier: activeParentID
            ) else {
                completionHandler(nil, [], false, NSError.fileProviderErrorForNonExistentItem(withIdentifier: activeID))
                return progress
            }

            progress.completedUnitCount = 1
            completionHandler(updatedItem, [], false, nil)
        } catch {
            completionHandler(nil, [], false, Self.mapFileProviderError(error))
        }

        return progress
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        guard !checkInvalidated() else {
            completionHandler(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            return progress
        }

        if identifier == .rootContainer {
            completionHandler(NSError.fileProviderErrorForRejectedDeletion(of: FileProviderItem.rootItem()))
            return progress
        }
        if identifier == FileProviderItem.reposIdentifier {
            let item = FileProviderItem.virtualContainer(
                identifier: FileProviderItem.reposIdentifier,
                directoryURL: layout.repos
            )
            completionHandler(NSError.fileProviderErrorForRejectedDeletion(of: item))
            return progress
        }
        if identifier == FileProviderItem.worktreesIdentifier {
            let item = FileProviderItem.virtualContainer(
                identifier: FileProviderItem.worktreesIdentifier,
                directoryURL: layout.worktrees
            )
            completionHandler(NSError.fileProviderErrorForRejectedDeletion(of: item))
            return progress
        }

        guard let resolved = FileProviderPathResolver.resolveExistingItem(
            identifier: identifier,
            layout: layout
        ) else {
            progress.completedUnitCount = 1
            completionHandler(nil)
            return progress
        }

        var statInfo = stat()
        guard lstat(resolved.url.path, &statInfo) == 0 else {
            progress.completedUnitCount = 1
            completionHandler(nil)
            return progress
        }

        let isSymlink = (statInfo.st_mode & S_IFMT) == S_IFLNK
        let isDirectory = !isSymlink && ((statInfo.st_mode & S_IFMT) == S_IFDIR)

        do {
            if isDirectory && !options.contains(.recursive) {
                let contents = try FileManager.default.contentsOfDirectory(atPath: resolved.url.path)
                if !contents.isEmpty {
                    completionHandler(NSFileProviderError(.directoryNotEmpty))
                    return progress
                }
            }
            if isSymlink {
                guard Darwin.unlink(resolved.url.path) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            } else {
                try FileManager.default.removeItem(at: resolved.url)
            }
            progress.completedUnitCount = 1
            completionHandler(nil)
        } catch {
            completionHandler(Self.mapFileProviderError(error))
        }

        return progress
    }

    func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest
    ) throws -> NSFileProviderEnumerator {
        if containerItemIdentifier == .trashContainer {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)
        }

        if containerItemIdentifier == .rootContainer || containerItemIdentifier == .workingSet {
            try? FileManager.default.createDirectory(at: layout.repos, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: layout.worktrees, withIntermediateDirectories: true)
            return FileProviderEnumerator(
                enumeratedItemIdentifier: containerItemIdentifier,
                layout: layout
            )
        }

        if containerItemIdentifier == FileProviderItem.reposIdentifier {
            try? FileManager.default.createDirectory(at: layout.repos, withIntermediateDirectories: true)
            return FileProviderEnumerator(
                enumeratedItemIdentifier: containerItemIdentifier,
                layout: layout
            )
        }

        if containerItemIdentifier == FileProviderItem.worktreesIdentifier {
            try? FileManager.default.createDirectory(at: layout.worktrees, withIntermediateDirectories: true)
            return FileProviderEnumerator(
                enumeratedItemIdentifier: containerItemIdentifier,
                layout: layout
            )
        }

        guard FileProviderPathResolver.resolveExistingItem(
            identifier: containerItemIdentifier,
            layout: layout
        ) != nil else {
            throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: containerItemIdentifier)
        }

        return FileProviderEnumerator(
            enumeratedItemIdentifier: containerItemIdentifier,
            layout: layout
        )
    }

    // MARK: - Helpers

    private func applyDateAttributes(
        from item: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        to url: URL
    ) throws {
        var attributes: [FileAttributeKey: Any] = [:]
        if fields.contains(.creationDate), let creationDate = item.creationDate ?? nil {
            attributes[.creationDate] = creationDate
        }
        if fields.contains(.contentModificationDate), let modDate = item.contentModificationDate ?? nil {
            attributes[.modificationDate] = modDate
        }
        if !attributes.isEmpty {
            try FileManager.default.setAttributes(attributes, ofItemAtPath: url.path)
        }
    }

    private func checkInvalidated() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isInvalidated
    }

    private static func mapFileProviderError(_ error: Error) -> Error {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain || nsError.domain == NSFileProviderErrorDomain {
            return nsError
        }
        return NSError(
            domain: NSCocoaErrorDomain,
            code: NSXPCConnectionReplyInvalid,
            userInfo: [NSUnderlyingErrorKey: nsError]
        )
    }
}
