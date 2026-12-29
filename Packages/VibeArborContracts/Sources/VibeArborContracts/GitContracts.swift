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
