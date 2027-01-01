import Foundation

/// Git working tree / index change classification.
public enum GitFileChangeStatus: String, Codable, Sendable, CaseIterable {
    case added
    case modified
    case deleted
    case renamed
    case untracked
    case conflicted
}

/// Single file entry in `GitRepoStatus`.
public struct GitFileChange: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(staged ? "S" : "U"):\(path)" }
    public let path: String
    public let status: GitFileChangeStatus
    public let staged: Bool

    public init(path: String, status: GitFileChangeStatus, staged: Bool) {
        self.path = path
        self.status = status
        self.staged = staged
    }
}

/// Repository HEAD and working tree status snapshot.
public struct GitRepoStatus: Codable, Sendable, Equatable {
    public let branch: String
    public let headOID: String?
    public let isDetached: Bool
    public let changes: [GitFileChange]

    public init(
        branch: String,
        headOID: String? = nil,
        isDetached: Bool = false,
        changes: [GitFileChange] = []
    ) {
        self.branch = branch
        self.headOID = headOID
        self.isDetached = isDetached
        self.changes = changes
    }
}

/// Unified diff entry for a file inside a repository.
public struct GitDiffEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let path: String
    public let oldPath: String?
    public let patch: String
    public let additions: Int
    public let deletions: Int

    public init(
        path: String,
        oldPath: String? = nil,
        patch: String,
        additions: Int,
        deletions: Int
    ) {
        self.path = path
        self.oldPath = oldPath
        self.patch = patch
        self.additions = additions
        self.deletions = deletions
    }
}

/// Aggregated working-tree change summary for workspace headers and sidebars.
public struct GitDiffSummary: Codable, Sendable, Equatable {
    public let changedFileCount: Int
    public let additions: Int
    public let deletions: Int

    public static let zero = GitDiffSummary(changedFileCount: 0, additions: 0, deletions: 0)

    public var hasChanges: Bool {
        changedFileCount > 0 || additions > 0 || deletions > 0
    }

    public init(changedFileCount: Int, additions: Int, deletions: Int) {
        self.changedFileCount = changedFileCount
        self.additions = additions
        self.deletions = deletions
    }
}

/// Metadata describing a Git worktree.
public struct GitWorktreeInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public let name: String
    public let path: String
    public let branch: String?
    public let headOID: String?
    public let isMain: Bool
    public let isLocked: Bool

    public init(
        name: String,
        path: String,
        branch: String? = nil,
        headOID: String? = nil,
        isMain: Bool = false,
        isLocked: Bool = false
    ) {
        self.name = name
        self.path = path
        self.branch = branch
        self.headOID = headOID
        self.isMain = isMain
        self.isLocked = isLocked
    }
}

/// Classification of a Git reference returned by the native history engine.
public enum GitRefKind: String, Codable, Sendable, CaseIterable {
    case head
    case localBranch
    case remoteBranch
    case tag
}

/// Compact reference badge attached to a commit node in the history graph.
public struct GitRefBadge: Codable, Sendable, Equatable, Identifiable {
    public var id: String { fullName }
    public let name: String
    public let fullName: String
    public let kind: GitRefKind
    public let isCurrent: Bool

    public init(
        name: String,
        fullName: String,
        kind: GitRefKind,
        isCurrent: Bool = false
    ) {
        self.name = name
        self.fullName = fullName
        self.kind = kind
        self.isCurrent = isCurrent
    }
}

/// Detailed Git reference entry returned by `NativeGitService.refs(repoPath:)`.
public struct GitRefItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String { fullName }
    public let name: String
    public let fullName: String
    public let kind: GitRefKind
    public let targetOID: String
    public let shortOID: String
    public let isCurrent: Bool
    public let remoteName: String?

    public init(
        name: String,
        fullName: String,
        kind: GitRefKind,
        targetOID: String,
        shortOID: String,
        isCurrent: Bool = false,
        remoteName: String? = nil
    ) {
        self.name = name
        self.fullName = fullName
        self.kind = kind
        self.targetOID = targetOID
        self.shortOID = shortOID
        self.isCurrent = isCurrent
        self.remoteName = remoteName
    }
}

/// Snapshot of HEAD state and sorted branches/tags for a repository.
public struct GitRefsSnapshot: Codable, Sendable, Equatable {
    public let headOID: String?
    public let headBranch: String?
    public let isDetached: Bool
    public let refs: [GitRefItem]

    public init(
        headOID: String? = nil,
        headBranch: String? = nil,
        isDetached: Bool = false,
        refs: [GitRefItem] = []
    ) {
        self.headOID = headOID
        self.headBranch = headBranch
        self.isDetached = isDetached
        self.refs = refs
    }
}

/// Commit graph traversal / ordering mode matching native `vibearbor_git_log_graph_json`.
public enum GitCommitSortMode: UInt8, Codable, Sendable, Equatable, CaseIterable {
    case date = 0
    case topological = 1
    case firstParent = 2
}

/// Single commit node in the paginated commit history graph.
public struct GitCommitNode: Codable, Sendable, Equatable, Identifiable {
    public var id: String { oid }
    public let oid: String
    public let shortOID: String
    public let parentOIDs: [String]
    public let subject: String
    public let body: String
    public let authorName: String
    public let authorEmail: String
    public let authorTimestamp: Int64
    public let committerTimestamp: Int64
    public let refs: [GitRefBadge]

    public init(
        oid: String,
        shortOID: String,
        parentOIDs: [String] = [],
        subject: String,
        body: String = "",
        authorName: String,
        authorEmail: String,
        authorTimestamp: Int64,
        committerTimestamp: Int64,
        refs: [GitRefBadge] = []
    ) {
        self.oid = oid
        self.shortOID = shortOID
        self.parentOIDs = parentOIDs
        self.subject = subject
        self.body = body
        self.authorName = authorName
        self.authorEmail = authorEmail
        self.authorTimestamp = authorTimestamp
        self.committerTimestamp = committerTimestamp
        self.refs = refs
    }
}

/// Paginated response from `NativeGitService.logGraph(...)`.
public struct GitCommitPage: Codable, Sendable, Equatable {
    public let commits: [GitCommitNode]
    public let hasMore: Bool
    public let nextSkip: Int
    public let headOID: String?

    public init(
        commits: [GitCommitNode] = [],
        hasMore: Bool = false,
        nextSkip: Int = 0,
        headOID: String? = nil
    ) {
        self.commits = commits
        self.hasMore = hasMore
        self.nextSkip = nextSkip
        self.headOID = headOID
    }
}

/// Commit metadata paired with bounded file diffs against a chosen parent.
public struct GitCommitDetail: Codable, Sendable, Equatable {
    public let commit: GitCommitNode
    public let files: [GitDiffEntry]
    public let truncated: Bool

    public init(
        commit: GitCommitNode,
        files: [GitDiffEntry] = [],
        truncated: Bool = false
    ) {
        self.commit = commit
        self.files = files
        self.truncated = truncated
    }
}

/// Query parameters for fetching a page of commit history.
public struct GitHistoryQuery: Codable, Sendable, Equatable {
    public let refFilter: String?
    public let allRefs: Bool
    public let sortMode: GitCommitSortMode
    public let skip: Int
    public let limit: Int

    public init(
        refFilter: String? = nil,
        allRefs: Bool = true,
        sortMode: GitCommitSortMode = .topological,
        skip: Int = 0,
        limit: Int = 100
    ) {
        self.refFilter = refFilter
        self.allRefs = allRefs
        self.sortMode = sortMode
        self.skip = skip
        self.limit = limit
    }
}

/// Raw exit code and UTF-8 outputs returned by `GitCommandWorker`.
public struct GitCommandOutput: Codable, Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// XPC interface exported by `GitCommandWorker` and consumed by the host `ProcessBroker`.
@objc(VAGitWorkerXPCProtocol)
public protocol GitWorkerXPCProtocol {
    func ping(reply: @escaping @Sendable (String, UInt64, Int32) -> Void)
    func runGitCLI(
        argv: [String],
        cwd: String,
        sshPrivateKeyPEM: String?,
        sshPublicKey: String?,
        httpsUsername: String?,
        httpsToken: String?,
        reply: @escaping @Sendable (Int32, String, String) -> Void
    )
    func statusJSON(repoPath: String, reply: @escaping @Sendable (Int32, String, String) -> Void)
    func diffJSON(repoPath: String, filePath: String?, reply: @escaping @Sendable (Int32, String, String) -> Void)
    func worktreeListJSON(repoPath: String, reply: @escaping @Sendable (Int32, String, String) -> Void)
}

/// Builds a configured `NSXPCInterface` for `GitWorkerXPCProtocol` with explicit collection class whitelisting.
public func makeGitWorkerXPCInterface() -> NSXPCInterface {
    let interface = NSXPCInterface(with: GitWorkerXPCProtocol.self)
    let runSelector = #selector(
        GitWorkerXPCProtocol.runGitCLI(
            argv:cwd:sshPrivateKeyPEM:sshPublicKey:httpsUsername:httpsToken:reply:
        )
    )

    if let argvClasses = NSSet(array: [NSArray.self, NSString.self]) as? Set<AnyHashable> {
        interface.setClasses(argvClasses, for: runSelector, argumentIndex: 0, ofReply: false)
    }

    return interface
}
