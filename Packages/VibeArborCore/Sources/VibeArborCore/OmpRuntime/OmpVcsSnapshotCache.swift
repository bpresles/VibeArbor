import Foundation

/// Worktree entry inside `OmpVcsSnapshot`, matching the `vibearbor-omp://local/_va_bridge/vcs/snapshot` JSON contract.
public struct OmpVcsWorktree: Codable, Sendable, Equatable {
    public let path: String
    public let branch: String?
    public let headSha: String?
    public let isMain: Bool

    public init(
        path: String,
        branch: String? = nil,
        headSha: String? = nil,
        isMain: Bool = false
    ) {
        self.path = path
        self.branch = branch
        self.headSha = headSha
        self.isMain = isMain
    }
}

/// Cached VCS status and worktree topology snapshot exposed synchronously over `/_va_bridge/vcs/snapshot`
/// and asynchronously via `vcs.refresh` / `vcs.snapshot`.
public struct OmpVcsSnapshot: Codable, Sendable, Equatable {
    public let repoRoot: String
    public let branch: String?
    public let headShortSha: String?
    public let dirtyCount: Int
    public let stagedCount: Int
    public let ahead: Int
    public let behind: Int
    public let worktrees: [OmpVcsWorktree]
    public let updatedAtMs: Double

    public init(
        repoRoot: String,
        branch: String? = nil,
        headShortSha: String? = nil,
        dirtyCount: Int = 0,
        stagedCount: Int = 0,
        ahead: Int = 0,
        behind: Int = 0,
        worktrees: [OmpVcsWorktree] = [],
        updatedAtMs: Double = Date().timeIntervalSince1970 * 1000.0
    ) {
        self.repoRoot = repoRoot
        self.branch = branch
        self.headShortSha = headShortSha
        self.dirtyCount = dirtyCount
        self.stagedCount = stagedCount
        self.ahead = ahead
        self.behind = behind
        self.worktrees = worktrees
        self.updatedAtMs = updatedAtMs
    }
}

/// Thread-safe, strictly non-blocking cache of `OmpVcsSnapshot` keyed by normalized worktree root path.
public final class OmpVcsSnapshotCache: @unchecked Sendable {
    public typealias Loader = @Sendable (_ worktreeRoot: String) async -> OmpVcsSnapshot?

    private struct CacheEntry {
        let snapshot: OmpVcsSnapshot
        let jsonData: Data
    }

    private let lock = NSLock()
    private var entries: [String: CacheEntry] = [:]
    private var _loader: Loader?

    public var loader: Loader? {
        get { lock.withLock { _loader } }
        set { lock.withLock { _loader = newValue } }
    }

    public init(loader: Loader? = nil) {
        self._loader = loader
    }

    /// Returns the cached `OmpVcsSnapshot` for `worktreeRoot` without blocking on I/O or XPC.
    public func snapshot(for worktreeRoot: String) -> OmpVcsSnapshot? {
        guard let key = Self.normalizeKey(worktreeRoot) else {
            return nil
        }
        return lock.withLock {
            entries[key]?.snapshot
        }
    }

    /// Returns pre-encoded JSON `Data` for `worktreeRoot` without blocking (`OmpSchemeHandler` sync GET).
    public func snapshotJSONData(for worktreeRoot: String) -> Data? {
        guard let key = Self.normalizeKey(worktreeRoot) else {
            return nil
        }
        return lock.withLock {
            entries[key]?.jsonData
        }
    }

    /// Stores `snapshot` and its pre-encoded JSON payload for `worktreeRoot` (or `snapshot.repoRoot`).
    public func store(_ snapshot: OmpVcsSnapshot, for worktreeRoot: String? = nil) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(snapshot) else {
            return
        }
        let entry = CacheEntry(snapshot: snapshot, jsonData: data)
        let targetKey = worktreeRoot.flatMap(Self.normalizeKey) ?? Self.normalizeKey(snapshot.repoRoot)
        let repoKey = Self.normalizeKey(snapshot.repoRoot)

        lock.withLock {
            if let targetKey {
                entries[targetKey] = entry
            }
            if let repoKey, entries[repoKey] == nil {
                entries[repoKey] = entry
            }
        }
    }

    /// Removes cached entries for `worktreeRoot`, or clears the entire cache when `nil`.
    public func invalidate(for worktreeRoot: String? = nil) {
        lock.withLock {
            if let worktreeRoot {
                if let key = Self.normalizeKey(worktreeRoot) {
                    entries.removeValue(forKey: key)
                }
            } else {
                entries.removeAll()
            }
        }
    }

    /// Invokes the injected async `loader` for `worktreeRoot` and updates the cache.
    @discardableResult
    public func refresh(worktreeRoot: String) async -> OmpVcsSnapshot? {
        guard let normalized = Self.normalizeKey(worktreeRoot) else {
            return nil
        }
        let currentLoader = lock.withLock { _loader }
        guard let currentLoader else {
            return snapshot(for: normalized)
        }
        guard let loaded = await currentLoader(normalized) else {
            invalidate(for: normalized)
            return nil
        }
        store(loaded, for: normalized)
        return loaded
    }

    private static func normalizeKey(_ rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
    }
}
