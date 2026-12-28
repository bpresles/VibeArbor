import Darwin
import FileProvider
import Foundation
import VibeArborCore

/// Enumerates workspace folders, files, and working-set changes filtered by `FileProviderPathFilter`.
final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    private let enumeratedItemIdentifier: NSFileProviderItemIdentifier
    private let layout: AppGroupContainer.LayoutURLs
    private let lock = NSLock()
    private var isInvalidated = false

    init(
        enumeratedItemIdentifier: NSFileProviderItemIdentifier,
        layout: AppGroupContainer.LayoutURLs
    ) {
        self.enumeratedItemIdentifier = enumeratedItemIdentifier
        self.layout = layout
        super.init()
    }

    func invalidate() {
        lock.lock()
        isInvalidated = true
        lock.unlock()
    }

    func enumerateItems(
        for observer: NSFileProviderEnumerationObserver,
        startingAt page: NSFileProviderPage
    ) {
        guard !checkInvalidated() else {
            observer.finishEnumeratingWithError(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            return
        }

        let allItems: [FileProviderItem]
        do {
            allItems = try collectItems()
        } catch {
            observer.finishEnumeratingWithError(error)
            return
        }

        let startIndex = Self.decodeOffset(from: page)
        guard startIndex <= allItems.count else {
            observer.finishEnumeratingWithError(NSFileProviderError(.pageExpired))
            return
        }

        let pageSize = max(1, min(observer.suggestedPageSize ?? 200, 200))
        let endIndex = min(startIndex + pageSize, allItems.count)
        let batch = Array(allItems[startIndex..<endIndex])

        if !batch.isEmpty {
            observer.didEnumerate(batch)
        }

        if endIndex < allItems.count {
            observer.finishEnumerating(upTo: Self.encodeOffset(endIndex))
        } else {
            observer.finishEnumerating(upTo: nil)
        }
    }

    func enumerateChanges(
        for observer: NSFileProviderChangeObserver,
        from anchor: NSFileProviderSyncAnchor
    ) {
        guard !checkInvalidated() else {
            observer.finishEnumeratingWithError(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
            return
        }

        let anchorTimestamp = Self.decodeTimestamp(from: anchor)
        let items: [FileProviderItem]
        do {
            items = try collectItems()
        } catch {
            observer.finishEnumeratingWithError(error)
            return
        }

        let updated: [FileProviderItem]
        if let anchorTimestamp {
            let anchorDate = Date(timeIntervalSince1970: anchorTimestamp)
            updated = items.filter { item in
                guard let modDate = item.contentModificationDate else { return true }
                return modDate >= anchorDate
            }
        } else {
            updated = items
        }

        if !updated.isEmpty {
            observer.didUpdate(updated)
        }

        let nextAnchor = Self.encodeTimestamp(Date().timeIntervalSince1970)
        observer.finishEnumeratingChanges(upTo: nextAnchor, moreComing: false)
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        let anchor = Self.encodeTimestamp(Date().timeIntervalSince1970)
        completionHandler(anchor)
    }

    // MARK: - Item Collection

    private func collectItems() throws -> [FileProviderItem] {
        if enumeratedItemIdentifier == .rootContainer {
            return [
                FileProviderItem.virtualContainer(
                    identifier: FileProviderItem.reposIdentifier,
                    directoryURL: layout.repos
                ),
                FileProviderItem.virtualContainer(
                    identifier: FileProviderItem.worktreesIdentifier,
                    directoryURL: layout.worktrees
                ),
            ]
        }

        if enumeratedItemIdentifier == .workingSet {
            var collected: [FileProviderItem] = [
                FileProviderItem.virtualContainer(
                    identifier: FileProviderItem.reposIdentifier,
                    directoryURL: layout.repos
                ),
                FileProviderItem.virtualContainer(
                    identifier: FileProviderItem.worktreesIdentifier,
                    directoryURL: layout.worktrees
                ),
            ]
            collectDescendants(
                under: layout.repos,
                parentIdentifier: FileProviderItem.reposIdentifier,
                into: &collected
            )
            collectDescendants(
                under: layout.worktrees,
                parentIdentifier: FileProviderItem.worktreesIdentifier,
                into: &collected
            )
            return collected
        }

        guard let resolved = FileProviderPathResolver.resolveExistingItem(
            identifier: enumeratedItemIdentifier,
            layout: layout
        ) else {
            throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: enumeratedItemIdentifier)
        }

        var statInfo = stat()
        guard lstat(resolved.url.path, &statInfo) == 0 else {
            throw NSError.fileProviderErrorForNonExistentItem(withIdentifier: enumeratedItemIdentifier)
        }

        let isRealDirectory = (statInfo.st_mode & S_IFMT) == S_IFDIR
        if !isRealDirectory {
            if let singleItem = FileProviderItem.fromDisk(
                url: resolved.url,
                identifier: enumeratedItemIdentifier,
                parentIdentifier: resolved.parentIdentifier
            ) {
                return [singleItem]
            }
            return []
        }

        return directChildren(of: resolved.url, parentIdentifier: enumeratedItemIdentifier)
    }

    private func directChildren(
        of directoryURL: URL,
        parentIdentifier: NSFileProviderItemIdentifier
    ) -> [FileProviderItem] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directoryURL.path))?.sorted() ?? []
        var children: [FileProviderItem] = []
        for name in names {
            let childRelativePath = "\(parentIdentifier.rawValue)/\(name)"
            guard !FileProviderPathFilter.isExcluded(relativePath: childRelativePath),
                  let scoped = FileProviderPathResolver.scopedRootAndSubpath(
                      for: childRelativePath,
                      layout: layout
                  ),
                  let safeChildURL = FileProviderPathFilter.resolveSafeParentAndLeafURL(
                      relativePath: scoped.subpath,
                      inside: [scoped.rootURL]
                  ) else {
                continue
            }

            let childID = NSFileProviderItemIdentifier(childRelativePath)
            if let item = FileProviderItem.fromDisk(
                url: safeChildURL,
                identifier: childID,
                parentIdentifier: parentIdentifier
            ) {
                children.append(item)
            }
        }
        return children
    }

    private func collectDescendants(
        under directoryURL: URL,
        parentIdentifier: NSFileProviderItemIdentifier,
        into results: inout [FileProviderItem]
    ) {
        let children = directChildren(of: directoryURL, parentIdentifier: parentIdentifier)
        for child in children {
            results.append(child)
            if child.contentType == .folder,
               let scoped = FileProviderPathResolver.scopedRootAndSubpath(
                   for: child.itemIdentifier.rawValue,
                   layout: layout
               ),
               let safeChildURL = FileProviderPathFilter.resolveSafeParentAndLeafURL(
                   relativePath: scoped.subpath,
                   inside: [scoped.rootURL]
               ) {
                collectDescendants(
                    under: safeChildURL,
                    parentIdentifier: child.itemIdentifier,
                    into: &results
                )
            }
        }
    }

    private func checkInvalidated() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isInvalidated
    }

    // MARK: - Page & Sync Anchor Encoding

    private static func decodeOffset(from page: NSFileProviderPage) -> Int {
        let raw = page.rawValue
        if raw == (NSFileProviderPage.initialPageSortedByDate as Data)
            || raw == (NSFileProviderPage.initialPageSortedByName as Data) {
            return 0
        }
        guard raw.count == MemoryLayout<Int>.size else {
            return 0
        }
        return raw.withUnsafeBytes { $0.load(as: Int.self) }
    }

    private static func encodeOffset(_ offset: Int) -> NSFileProviderPage {
        var value = offset
        return NSFileProviderPage(rawValue: Data(bytes: &value, count: MemoryLayout<Int>.size))
    }

    private static func encodeTimestamp(_ epochSeconds: TimeInterval) -> NSFileProviderSyncAnchor {
        var bits = epochSeconds.bitPattern
        return NSFileProviderSyncAnchor(rawValue: Data(bytes: &bits, count: MemoryLayout<UInt64>.size))
    }

    private static func decodeTimestamp(from anchor: NSFileProviderSyncAnchor) -> TimeInterval? {
        let raw = anchor.rawValue
        guard raw.count == MemoryLayout<UInt64>.size else {
            return nil
        }
        let bits = raw.withUnsafeBytes { $0.load(as: UInt64.self) }
        return TimeInterval(bitPattern: bits)
    }
}
