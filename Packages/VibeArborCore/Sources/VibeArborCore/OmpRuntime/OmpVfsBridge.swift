import Darwin
import Foundation
import Security

/// Path containment validator for the WebKit `oh-my-pi` VFS bridge.
///
/// Reuses `ACPPermissionPolicy.canonicalizePath` to enforce strict confinement to either:
/// - the active canonical `worktreeRoot` (provided it resides inside `allowedWorktreeRoots`), or
/// - `ompConfigRoot` (`<AppGroup>/VibeArborInternal.noindex/omp`).
///
/// Explicitly rejects `VibeArborInternal.noindex/db/`, custom `protectedDBURL`, symlink escapes,
/// `..` traversal, and NUL bytes.
public struct OmpPathContainment: Sendable {
    public enum RootKind: Sendable, Equatable {
        case worktree
        case ompConfig
    }

    public struct ResolvedTarget: Sendable, Equatable {
        public let url: URL
        public let rootKind: RootKind
    }

    public let ompConfigRoot: URL
    public let allowedWorktreeRoots: [URL]
    public let protectedDBURL: URL

    public init(
        ompConfigRoot: URL,
        allowedWorktreeRoots: [URL],
        protectedDBURL: URL
    ) {
        self.ompConfigRoot = Self.canonicalizeDirectoryURL(ompConfigRoot)
        self.allowedWorktreeRoots = allowedWorktreeRoots.map(Self.canonicalizeDirectoryURL)
        self.protectedDBURL = Self.canonicalizeDirectoryURL(protectedDBURL)
    }

    /// Canonicalizes `worktreeRoot` and verifies it resides inside `allowedWorktreeRoots`
    /// and outside `protectedDBURL`.
    public func canonicalizeAllowedWorktreeRoot(_ worktreeRoot: String) -> URL? {
        let trimmed = worktreeRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isSafeRawPath(trimmed),
              let canonical = ACPPermissionPolicy.canonicalizePath(trimmed, relativeTo: nil),
              !isInsideProtectedDB(canonical)
        else {
            return nil
        }

        let sitsInAllowedRoot = allowedWorktreeRoots.contains { allowedRoot in
            Self.isPath(canonical, insideDirectory: allowedRoot)
        }
        return sitsInAllowedRoot ? canonical : nil
    }

    /// Resolves `rawPath` against `worktreeRoot` or `ompConfigRoot` and enforces containment.
    public func resolve(_ rawPath: String, worktreeRoot: String) -> ResolvedTarget? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isSafeRawPath(trimmed) else {
            return nil
        }

        let canonicalWorktree = canonicalizeAllowedWorktreeRoot(worktreeRoot)
        let isAbsolute = trimmed.hasPrefix("/")

        if !isAbsolute {
            // Relative paths may only target the active allowed worktree.
            guard let canonicalWorktree else {
                return nil
            }
            let lexicalURL = canonicalWorktree.appendingPathComponent(trimmed, isDirectory: false).standardizedFileURL
            guard !isInsideProtectedDB(lexicalURL),
                  let resolved = ACPPermissionPolicy.canonicalizePath(trimmed, relativeTo: canonicalWorktree),
                  !isInsideProtectedDB(resolved),
                  Self.isPath(resolved, insideDirectory: canonicalWorktree)
            else {
                return nil
            }
            return ResolvedTarget(url: resolved, rootKind: .worktree)
        }

        let lexicalURL = URL(fileURLWithPath: trimmed).standardizedFileURL
        guard !isInsideProtectedDB(lexicalURL),
              let resolved = ACPPermissionPolicy.canonicalizePath(trimmed, relativeTo: nil),
              !isInsideProtectedDB(resolved)
        else {
            return nil
        }

        // Check `ompConfigRoot` and `canonicalWorktree` (neither may escape into `protectedDBURL`).
        let canonicalOmpRoot = Self.canonicalizeDirectoryURL(ompConfigRoot)
        if Self.isPath(resolved, insideDirectory: canonicalOmpRoot) {
            return ResolvedTarget(url: resolved, rootKind: .ompConfig)
        }

        if let canonicalWorktree, Self.isPath(resolved, insideDirectory: canonicalWorktree) {
            return ResolvedTarget(url: resolved, rootKind: .worktree)
        }

        return nil
    }

    public func isInsideProtectedDB(_ candidate: URL) -> Bool {
        if Self.isPath(candidate, insideDirectory: protectedDBURL) {
            return true
        }
        let path = Self.normalizeSystemPrefix(candidate.path).lowercased()
        return path.contains("/vibearborinternal.noindex/db/")
            || path.hasSuffix("/vibearborinternal.noindex/db")
    }

    public static func isPath(_ candidate: URL, insideDirectory directory: URL) -> Bool {
        let dirPath = normalizeSystemPrefix(directory.path).lowercased()
        let candPath = normalizeSystemPrefix(candidate.path).lowercased()
        if candPath == dirPath {
            return true
        }
        let prefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        return candPath.hasPrefix(prefix)
    }

    /// Resolves `rawPath` for `rm` without following a final symbolic link component.
    ///
    /// When the final path component inside an allowed root is a symlink (`lstat == S_IFLNK`),
    /// verifies the *parent directory* is contained within allowed roots and outside `protectedDBURL`,
    /// returning the symlink's own URL so `rm` unlinks the symlink instead of deleting its target.
    public func resolveSymlinkLeafForRm(_ rawPath: String, worktreeRoot: String) -> ResolvedTarget? {
        var trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isSafeRawPath(trimmed) else {
            return nil
        }
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty, trimmed != "/" else {
            return nil
        }

        let parentRaw: String
        let leaf: String
        if let lastSlash = trimmed.lastIndex(of: "/") {
            leaf = String(trimmed[trimmed.index(after: lastSlash)...])
            parentRaw = lastSlash == trimmed.startIndex ? "/" : String(trimmed[..<lastSlash])
        } else {
            leaf = trimmed
            parentRaw = "."
        }

        guard !leaf.isEmpty, leaf != ".", leaf != ".." else {
            return nil
        }

        guard let parentTarget = resolve(parentRaw, worktreeRoot: worktreeRoot) else {
            return nil
        }

        let candidateURL = parentTarget.url.appendingPathComponent(leaf, isDirectory: false)
        guard !isInsideProtectedDB(candidateURL) else {
            return nil
        }

        var lst = stat()
        guard lstat(candidateURL.path, &lst) == 0,
              (lst.st_mode & S_IFMT) == S_IFLNK
        else {
            return nil
        }

        return ResolvedTarget(url: candidateURL, rootKind: parentTarget.rootKind)
    }

    private static func normalizeSystemPrefix(_ path: String) -> String {
        for alias in ["/private/var", "/private/tmp", "/private/etc"] {
            if path == alias || path.hasPrefix(alias + "/") {
                return String(path.dropFirst("/private".count))
            }
        }
        return path
    }

    private static func isSafeRawPath(_ path: String) -> Bool {
        guard !path.isEmpty,
              !path.contains("\0"),
              !path.contains("\\")
        else {
            return false
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        return !segments.contains("..")
    }

    private static func canonicalizeDirectoryURL(_ url: URL) -> URL {
        ACPPermissionPolicy.canonicalizePath(url.path, relativeTo: nil) ?? url.standardizedFileURL
    }
}

/// Native Swift VFS bridge backing the `oh-my-pi` WebKit runtime (`_va_bridge/vfs/*` and `vfs.*` messages).
///
/// Cross-platform (Foundation/POSIX/Security only) so all security invariants and hydration rules
/// run under `swift test` on macOS as well as on iPadOS.
public final class OmpVfsBridge: @unchecked Sendable {
    public static let maxSyncReadBytes = 1_048_576 // 1 MiB
    public static let maxAsyncReadBytes = 16_777_216 // 16 MiB
    public static let maxAsyncWriteBytes = 16_777_216 // 16 MiB
    public static let maxHydratedConfigBytes = 262_144 // 256 KiB
    public static let maxHydratedEntries = 2_000

    private static let ompConfigHydratedExtensions: Set<String> = [
        "md", "json", "yaml", "yml", "jsonl", "toml",
    ]
    private static let repoRootConfigFilenames: Set<String> = [
        "AGENTS.md", "CLAUDE.md", "package.json", "mcp.json", ".mcp.json",
    ]
    private static let excludedDirectoryNames: Set<String> = [
        "node_modules", "build", "DerivedData", ".build",
    ]

    public let bridgeToken: String
    public let ompConfigRoot: URL
    public let containment: OmpPathContainment
    private let permissionPolicy: ACPPermissionPolicy

    private let mutationLock = NSLock()
    private var _onFilesMutated: (@Sendable ([String]) -> Void)?
    private var pendingMutatedPaths: [String] = []
    private var pendingMutatedPathSet: Set<String> = []
    private var mutationDebounceWorkItem: DispatchWorkItem?
    private var mutationDebounceGeneration: UInt64 = 0
    private var _onOmpConfigMutated: (@Sendable ([String]) -> Void)?
    private var pendingOmpConfigPaths: [String] = []
    private var pendingOmpConfigPathSet: Set<String> = []
    private var ompConfigDebounceWorkItem: DispatchWorkItem?
    private var ompConfigDebounceGeneration: UInt64 = 0
    private var _onOmpSessionsMutated: (@Sendable () -> Void)?
    private var ompSessionsDebounceWorkItem: DispatchWorkItem?
    private var ompSessionsDebounceGeneration: UInt64 = 0
    private let mutationDebounceQueue = DispatchQueue(label: "app.vibearbor.omp.vfs.mutation-debounce")

    /// Optional callback invoked with 150 ms debounced, batched absolute paths whenever OMP mutates
    /// (writes, appends, creates, renames, or deletes) files/directories inside the workspace.
    public var onFilesMutated: (@Sendable ([String]) -> Void)? {
        get {
            mutationLock.withLock { _onFilesMutated }
        }
        set {
            mutationLock.withLock {
                _onFilesMutated = newValue
                if newValue == nil {
                    mutationDebounceGeneration &+= 1
                    mutationDebounceWorkItem?.cancel()
                    mutationDebounceWorkItem = nil
                    pendingMutatedPaths.removeAll()
                    pendingMutatedPathSet.removeAll()
                }
            }
        }
    }

    /// Optional callback invoked with 150 ms debounced, batched absolute paths whenever OMP writes
    /// or renames files inside `ompConfigRoot` (without triggering workspace Git/HMR refreshes).
    public var onOmpConfigMutated: (@Sendable ([String]) -> Void)? {
        get {
            mutationLock.withLock { _onOmpConfigMutated }
        }
        set {
            mutationLock.withLock {
                _onOmpConfigMutated = newValue
                if newValue == nil {
                    ompConfigDebounceGeneration &+= 1
                    ompConfigDebounceWorkItem?.cancel()
                    ompConfigDebounceWorkItem = nil
                    pendingOmpConfigPaths.removeAll()
                    pendingOmpConfigPathSet.removeAll()
                }
            }
        }
    }

    /// Optional callback invoked with 300 ms debounced notification whenever session transcripts
    /// under `<ompConfigRoot>/agent/sessions/` are written or mutated (strictly isolated from `onOmpConfigMutated`).
    public var onOmpSessionsMutated: (@Sendable () -> Void)? {
        get {
            mutationLock.withLock { _onOmpSessionsMutated }
        }
        set {
            mutationLock.withLock {
                _onOmpSessionsMutated = newValue
                if newValue == nil {
                    ompSessionsDebounceGeneration &+= 1
                    ompSessionsDebounceWorkItem?.cancel()
                    ompSessionsDebounceWorkItem = nil
                }
            }
        }
    }

    public init(
        appGroupContainer: AppGroupContainer = AppGroupContainer(),
        ompConfigRoot: URL? = nil,
        allowedWorktreeRoots: [URL]? = nil,
        protectedDBURL: URL? = nil,
        bridgeToken: String? = nil,
        onFilesMutated: (@Sendable ([String]) -> Void)? = nil
    ) {
        let layout = appGroupContainer.layoutURLs()
        let rawOmpRoot = ompConfigRoot ?? layout.internalRoot.appendingPathComponent("omp", isDirectory: true)
        let resolvedOmpRoot = ACPPermissionPolicy.canonicalizePath(rawOmpRoot.path, relativeTo: nil)
            ?? rawOmpRoot.standardizedFileURL
        let rawAllowedRoots = allowedWorktreeRoots ?? [layout.repos, layout.worktrees]
        let rawProtectedDB = protectedDBURL ?? layout.db

        self.ompConfigRoot = resolvedOmpRoot
        self.containment = OmpPathContainment(
            ompConfigRoot: resolvedOmpRoot,
            allowedWorktreeRoots: rawAllowedRoots,
            protectedDBURL: rawProtectedDB
        )
        self.permissionPolicy = ACPPermissionPolicy(protectedDBURL: rawProtectedDB)
        if let bridgeToken, !bridgeToken.isEmpty {
            self.bridgeToken = bridgeToken
        } else {
            self.bridgeToken = Self.generateBridgeToken()
        }
        self._onFilesMutated = onFilesMutated
    }

    deinit {
        mutationLock.withLock {
            mutationDebounceGeneration &+= 1
            mutationDebounceWorkItem?.cancel()
            mutationDebounceWorkItem = nil
            pendingMutatedPaths.removeAll()
            pendingMutatedPathSet.removeAll()
            ompConfigDebounceGeneration &+= 1
            ompConfigDebounceWorkItem?.cancel()
            ompConfigDebounceWorkItem = nil
            pendingOmpConfigPaths.removeAll()
            pendingOmpConfigPathSet.removeAll()
            ompSessionsDebounceGeneration &+= 1
            ompSessionsDebounceWorkItem?.cancel()
            ompSessionsDebounceWorkItem = nil
        }
    }

    // MARK: - Token & Base64URL Helpers

    /// Generates a 32-byte CSPRNG token encoded as unpadded base64url.
    public static func generateBridgeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            arc4random_buf(&bytes, bytes.count)
        }
        return base64URLEncode(Data(bytes))
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecodeUTF8(_ encoded: String) -> String? {
        guard !encoded.isEmpty else {
            return nil
        }
        for scalar in encoded.unicodeScalars {
            let v = scalar.value
            let isAlphaNum = (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || (v >= 48 && v <= 57)
            let isURLSafe = (v == 45 || v == 95) // '-' or '_'
            guard isAlphaNum || isURLSafe else {
                return nil
            }
        }

        let remainder = encoded.count % 4
        guard remainder != 1 else {
            return nil
        }

        var base64 = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }

        guard let data = Data(base64Encoded: base64),
              let decoded = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return decoded
    }

    /// Constant-time string comparison to avoid timing side-channels on `X-VA-Bridge-Token`.
    public static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        let maxLen = max(a.count, b.count)
        var diff: UInt = UInt(a.count ^ b.count)
        for i in 0..<maxLen {
            let av: UInt8 = i < a.count ? a[i] : 0
            let bv: UInt8 = i < b.count ? b[i] : 0
            diff |= UInt(av ^ bv)
        }
        return diff == 0
    }

    public func matchesBridgeToken(_ candidate: String?) -> Bool {
        guard let candidate, !candidate.isEmpty, !bridgeToken.isEmpty else {
            return false
        }
        return Self.constantTimeEquals(bridgeToken, candidate)
    }

    // MARK: - On-Demand ompConfigRoot

    @discardableResult
    public func ensureOmpConfigRoot() throws -> URL {
        try FileManager.default.createDirectory(at: ompConfigRoot, withIntermediateDirectories: true)
        return ACPPermissionPolicy.canonicalizePath(ompConfigRoot.path, relativeTo: nil) ?? ompConfigRoot
    }

    // MARK: - Synchronous Bridge GET Handler

    /// Executes a non-blocking local POSIX/Foundation VFS read (`stat`, `readdir`, `read`, `realpath`).
    /// Never awaits async/XPC work.
    public func handleSyncGet(
        op: String,
        encodedPath: String,
        worktreeRoot: String
    ) -> (status: Int, data: Data, mime: String) {
        guard ["stat", "readdir", "read", "realpath"].contains(op) else {
            return jsonResponse(status: 400, payload: ["code": "EINVAL", "error": "Unsupported VFS operation '\(op)'."])
        }

        guard let rawPath = Self.base64URLDecodeUTF8(encodedPath),
              !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return jsonResponse(status: 400, payload: ["code": "EINVAL", "error": "Invalid base64url encoded path."])
        }

        // Create `ompConfigRoot` on demand if the request targets it directly.
        if Self.looksLikeOmpConfigTarget(rawPath, ompConfigRoot: ompConfigRoot) {
            _ = try? ensureOmpConfigRoot()
        }

        guard let resolved = containment.resolve(rawPath, worktreeRoot: worktreeRoot) else {
            return jsonResponse(status: 403, payload: ["code": "EACCES", "error": "Path access denied by VFS containment."])
        }

        if isSensitiveTarget(resolved, worktreeRoot: worktreeRoot) {
            return jsonResponse(
                status: 403,
                payload: ["code": "EACCES", "denied": true, "sensitive": true, "error": "Access to sensitive file '\(resolved.url.lastPathComponent)' is denied."]
            )
        }

        switch op {
        case "stat":
            return performSyncStat(at: resolved.url)
        case "readdir":
            return performSyncReaddir(at: resolved.url, worktreeRoot: worktreeRoot)
        case "read":
            return performSyncRead(at: resolved.url)
        case "realpath":
            return performSyncRealpath(at: resolved.url)
        default:
            return jsonResponse(status: 400, payload: ["code": "EINVAL", "error": "Unsupported VFS operation '\(op)'."])
        }
    }

    // MARK: - Asynchronous VFS Operations

    /// Executes a sandboxed VFS operation (`read`, `write`, `append`, `mkdir`, `rename`, `rm`, `stat`, `readdir`, `realpath`).
    public func handleAsyncOp(
        _ body: [String: Any],
        worktreeRoot: String,
        canMutateWorktree: Bool
    ) async -> [String: Any] {
        guard let op = body["op"] as? String, !op.isEmpty else {
            return errorPayload(code: "EINVAL", message: "Missing required 'op' field.")
        }

        let rawPath = (body["path"] as? String) ?? (body["oldPath"] as? String) ?? ""
        guard !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return errorPayload(code: "EINVAL", message: "Missing required 'path' field.")
        }

        let isMutatingOp = ["write", "append", "mkdir", "rename", "rm"].contains(op)
        if isMutatingOp, Self.looksLikeOmpConfigTarget(rawPath, ompConfigRoot: ompConfigRoot) {
            _ = try? ensureOmpConfigRoot()
        } else if op == "stat" || op == "readdir" || op == "realpath",
                  Self.looksLikeOmpConfigTarget(rawPath, ompConfigRoot: ompConfigRoot)
        {
            _ = try? ensureOmpConfigRoot()
        }

        // For `rm` on an in-root symlink, unlink the symlink itself without following it to its target.
        if op == "rm",
           let symlinkTarget = containment.resolveSymlinkLeafForRm(rawPath, worktreeRoot: worktreeRoot)
        {
            if Self.isSensitiveFilename(symlinkTarget.url.lastPathComponent) {
                return errorPayload(
                    code: "EACCES",
                    message: "Access to sensitive file '\(symlinkTarget.url.lastPathComponent)' is denied.",
                    denied: true,
                    extra: ["sensitive": true]
                )
            }
            if symlinkTarget.rootKind == .worktree && !canMutateWorktree {
                return errorPayload(
                    code: "EACCES",
                    message: "Worktree mutation is not permitted when canMutateWorktree is false.",
                    denied: true
                )
            }
            guard Darwin.unlink(symlinkTarget.url.path) == 0 else {
                return posixErrorPayload(errnoCode: errno, path: symlinkTarget.url.path)
            }
            if symlinkTarget.rootKind == .worktree {
                recordWorkspaceMutation([symlinkTarget.url.path])
            }
            return ["ok": true]
        }

        guard let resolved = containment.resolve(rawPath, worktreeRoot: worktreeRoot) else {
            return errorPayload(code: "EACCES", message: "Path '\(rawPath)' denied by VFS containment.", denied: true)
        }

        if isSensitiveTarget(resolved, worktreeRoot: worktreeRoot) {
            return errorPayload(
                code: "EACCES",
                message: "Access to sensitive file '\(resolved.url.lastPathComponent)' is denied.",
                denied: true,
                extra: ["sensitive": true]
            )
        }

        if isMutatingOp, resolved.rootKind == .worktree, !canMutateWorktree {
            return errorPayload(
                code: "EACCES",
                message: "Worktree mutation is not permitted when canMutateWorktree is false.",
                denied: true
            )
        }

        switch op {
        case "stat":
            let syncResult = performSyncStat(at: resolved.url)
            return decodeSyncJSONResult(syncResult, mergeOK: syncResult.status == 200)

        case "readdir":
            let syncResult = performSyncReaddir(at: resolved.url, worktreeRoot: worktreeRoot)
            return decodeSyncJSONResult(syncResult, mergeOK: syncResult.status == 200)

        case "realpath":
            let syncResult = performSyncRealpath(at: resolved.url)
            return decodeSyncJSONResult(syncResult, mergeOK: syncResult.status == 200)

        case "read":
            return performAsyncRead(at: resolved.url)

        case "write":
            return performAsyncWrite(
                body: body,
                rawPath: rawPath,
                resolved: resolved,
                worktreeRoot: worktreeRoot,
                append: false
            )

        case "append":
            return performAsyncWrite(
                body: body,
                rawPath: rawPath,
                resolved: resolved,
                worktreeRoot: worktreeRoot,
                append: true
            )

        case "mkdir":
            return performAsyncMkdir(
                body: body,
                rawPath: rawPath,
                resolved: resolved,
                worktreeRoot: worktreeRoot
            )

        case "rename":
            return performAsyncRename(
                body: body,
                source: resolved,
                worktreeRoot: worktreeRoot,
                canMutateWorktree: canMutateWorktree
            )

        case "rm":
            return performAsyncRm(
                body: body,
                resolved: resolved,
                worktreeRoot: worktreeRoot
            )

        default:
            return errorPayload(code: "EINVAL", message: "Unsupported VFS operation '\(op)'.")
        }
    }

    // MARK: - Hydration Payload

    /// Builds the `vfs` hydration payload pushed to `OmpAgentRuntime` on `runtime.ready` / workspace switch.
    public func buildHydrationPayload(worktreeRoot: String) async -> [String: Any] {
        let canonicalOmpRoot = (try? ensureOmpConfigRoot()) ?? ompConfigRoot
        let canonicalWorktree = containment.canonicalizeAllowedWorktreeRoot(worktreeRoot)

        var entries: [[String: Any]] = []
        var seenPaths = Set<String>()

        // 1. Hydrate `ompConfigRoot` config files (<= 256 KiB/file) and metadata.
        collectHydrationEntries(
            under: canonicalOmpRoot,
            rootKind: .ompConfig,
            worktreeRoot: worktreeRoot,
            hydrateAllConfigExtensions: true,
            into: &entries,
            seenPaths: &seenPaths
        )

        // 2. Hydrate repo small config files first so they always fit within the 2,000-entry cap.
        if let canonicalWorktree {
            collectPriorityRepoConfigs(
                under: canonicalWorktree,
                worktreeRoot: canonicalWorktree.path,
                into: &entries,
                seenPaths: &seenPaths
            )
            collectHydrationEntries(
                under: canonicalWorktree,
                rootKind: .worktree,
                worktreeRoot: canonicalWorktree.path,
                hydrateAllConfigExtensions: false,
                into: &entries,
                seenPaths: &seenPaths
            )
        }

        if entries.count > Self.maxHydratedEntries {
            entries = Array(entries.prefix(Self.maxHydratedEntries))
        }

        return [
            "ompConfigRoot": canonicalOmpRoot.path,
            "worktreeRoot": canonicalWorktree?.path ?? worktreeRoot,
            "bridgeToken": bridgeToken,
            "entries": entries,
        ]
    }

    // MARK: - Sync POSIX Implementations

    private func performSyncStat(at url: URL) -> (status: Int, data: Data, mime: String) {
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            return posixErrorResponse(errnoCode: errno, path: url.path)
        }
        return jsonResponse(status: 200, payload: statDictionary(from: st, isSymlink: isSymlinkAt(url.path)))
    }

    private func performSyncReaddir(at url: URL, worktreeRoot: String) -> (status: Int, data: Data, mime: String) {
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            return posixErrorResponse(errnoCode: errno, path: url.path)
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            return jsonResponse(status: 400, payload: ["code": "ENOTDIR", "error": "Target is not a directory."])
        }

        let rawNames: [String]
        do {
            rawNames = try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
        } catch let error as NSError {
            let status = error.code == NSFileReadNoSuchFileError ? 404 : 500
            let code = status == 404 ? "ENOENT" : "EIO"
            return jsonResponse(status: status, payload: ["code": code, "error": error.localizedDescription])
        }

        var names: [String] = []
        var withFileTypes: [[String: Any]] = []
        for name in rawNames {
            let childURL = url.appendingPathComponent(name, isDirectory: false)
            guard containment.resolve(childURL.path, worktreeRoot: worktreeRoot) != nil else {
                continue
            }
            var childStat = stat()
            let symlinkFlag = isSymlinkAt(childURL.path)
            let statOK = stat(childURL.path, &childStat) == 0
            names.append(name)
            withFileTypes.append([
                "name": name,
                "isFile": statOK && (childStat.st_mode & S_IFMT) == S_IFREG,
                "isDirectory": statOK && (childStat.st_mode & S_IFMT) == S_IFDIR,
                "isSymbolicLink": symlinkFlag,
            ])
        }

        return jsonResponse(
            status: 200,
            payload: [
                "entries": names,
                "withFileTypes": withFileTypes,
            ]
        )
    }

    private func performSyncRead(at url: URL) -> (status: Int, data: Data, mime: String) {
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            return posixErrorResponse(errnoCode: errno, path: url.path)
        }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFDIR {
            return jsonResponse(status: 400, payload: ["code": "EISDIR", "error": "Cannot read a directory."])
        }
        guard fileType == S_IFREG else {
            return jsonResponse(status: 400, payload: ["code": "EINVAL", "error": "Target is not a regular file."])
        }
        guard Int64(st.st_size) <= Int64(Self.maxSyncReadBytes) else {
            return jsonResponse(
                status: 413,
                payload: ["code": "EFBIG", "error": "File exceeds 1 MiB synchronous read limit (\(st.st_size) bytes)."]
            )
        }

        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else {
            return posixErrorResponse(errnoCode: errno, path: url.path)
        }
        defer { Darwin.close(fd) }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let bytesRead = Darwin.read(fd, &chunk, chunk.count)
            if bytesRead > 0 {
                if buffer.count + bytesRead > Self.maxSyncReadBytes {
                    return jsonResponse(
                        status: 413,
                        payload: ["code": "EFBIG", "error": "File exceeds 1 MiB synchronous read limit."]
                    )
                }
                buffer.append(chunk, count: bytesRead)
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return posixErrorResponse(errnoCode: errno, path: url.path)
            }
        }

        let mtimeMs = Double(st.st_mtimespec.tv_sec) * 1000.0 + Double(st.st_mtimespec.tv_nsec) / 1_000_000.0
        return jsonResponse(
            status: 200,
            payload: [
                "found": true,
                "kind": "file",
                "contentBase64": buffer.base64EncodedString(),
                "size": buffer.count,
                "mtimeMs": mtimeMs,
                "mode": Int(st.st_mode),
            ]
        )
    }

    private func performSyncRealpath(at url: URL) -> (status: Int, data: Data, mime: String) {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            return posixErrorResponse(errnoCode: errno, path: url.path)
        }
        return jsonResponse(status: 200, payload: ["path": url.path])
    }

    // MARK: - Async File Operations

    private func performAsyncRead(at url: URL) -> [String: Any] {
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            return posixErrorPayload(errnoCode: errno, path: url.path)
        }
        guard (st.st_mode & S_IFMT) != S_IFDIR else {
            return errorPayload(code: "EISDIR", message: "Cannot read a directory.")
        }
        guard Int64(st.st_size) <= Int64(Self.maxAsyncReadBytes) else {
            return errorPayload(code: "EFBIG", message: "File exceeds maximum async read size (\(Self.maxAsyncReadBytes) bytes).")
        }
        do {
            let data = try Data(contentsOf: url)
            return [
                "ok": true,
                "contentBase64": data.base64EncodedString(),
                "size": data.count,
            ]
        } catch {
            return errorPayload(code: "EIO", message: error.localizedDescription)
        }
    }

    private func performAsyncWrite(
        body: [String: Any],
        rawPath: String,
        resolved: OmpPathContainment.ResolvedTarget,
        worktreeRoot: String,
        append: Bool
    ) -> [String: Any] {
        guard let contentBase64 = body["contentBase64"] as? String else {
            return errorPayload(code: "EINVAL", message: "Missing or malformed 'contentBase64'.")
        }
        let maxBase64Chars = ((Self.maxAsyncWriteBytes + 2) / 3) * 4 + 4
        if contentBase64.utf8.count > maxBase64Chars {
            return errorPayload(
                code: "EFBIG",
                message: "Write payload exceeds maximum async write size (\(Self.maxAsyncWriteBytes) bytes)."
            )
        }
        guard let data = Data(base64Encoded: contentBase64) else {
            return errorPayload(code: "EINVAL", message: "Missing or malformed 'contentBase64'.")
        }
        guard data.count <= Self.maxAsyncWriteBytes else {
            return errorPayload(
                code: "EFBIG",
                message: "Write payload exceeds maximum async write size (\(Self.maxAsyncWriteBytes) bytes)."
            )
        }

        var preStat = stat()
        if stat(resolved.url.path, &preStat) == 0 && (preStat.st_mode & S_IFMT) == S_IFDIR {
            return errorPayload(code: "EISDIR", message: "Cannot write to a directory.")
        }

        let parentDir = resolved.url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            return errorPayload(code: "EIO", message: error.localizedDescription)
        }

        // Re-check containment after creating parent directories to defeat symlink races.
        guard let rechecked = containment.resolve(rawPath, worktreeRoot: worktreeRoot),
              rechecked.rootKind == resolved.rootKind,
              !isSensitiveTarget(rechecked, worktreeRoot: worktreeRoot)
        else {
            return errorPayload(code: "EACCES", message: "Containment re-check failed after directory creation.", denied: true)
        }

        var postStat = stat()
        if stat(rechecked.url.path, &postStat) == 0 && (postStat.st_mode & S_IFMT) == S_IFDIR {
            return errorPayload(code: "EISDIR", message: "Cannot write to a directory.")
        }

        do {
            if append && FileManager.default.fileExists(atPath: rechecked.url.path) {
                let handle = try FileHandle(forWritingTo: rechecked.url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: rechecked.url, options: .atomic)
            }
            if rechecked.rootKind == .worktree {
                recordWorkspaceMutation([rechecked.url.path])
            } else if rechecked.rootKind == .ompConfig {
                recordOmpConfigMutation([rechecked.url.path])
            }
            return [
                "ok": true,
                "path": rechecked.url.path,
                "bytesWritten": data.count,
            ]
        } catch {
            return errorPayload(code: "EIO", message: error.localizedDescription)
        }
    }

    private func performAsyncMkdir(
        body: [String: Any],
        rawPath: String,
        resolved: OmpPathContainment.ResolvedTarget,
        worktreeRoot: String
    ) -> [String: Any] {
        let recursive = (body["recursive"] as? Bool) ?? false
        if !recursive {
            let parentPath = resolved.url.deletingLastPathComponent().path
            var isParentDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: parentPath, isDirectory: &isParentDir),
                  isParentDir.boolValue
            else {
                return errorPayload(code: "ENOENT", message: "Parent directory does not exist.")
            }
        }

        do {
            try FileManager.default.createDirectory(at: resolved.url, withIntermediateDirectories: recursive)
        } catch {
            return errorPayload(code: "EIO", message: error.localizedDescription)
        }

        // Re-check containment after directory creation.
        guard containment.resolve(rawPath, worktreeRoot: worktreeRoot) != nil else {
            return errorPayload(code: "EACCES", message: "Containment re-check failed after mkdir.", denied: true)
        }

        if resolved.rootKind == .worktree {
            recordWorkspaceMutation([resolved.url.path])
        }
        return [
            "ok": true,
            "path": resolved.url.path,
        ]
    }

    private func performAsyncRename(
        body: [String: Any],
        source: OmpPathContainment.ResolvedTarget,
        worktreeRoot: String,
        canMutateWorktree: Bool
    ) -> [String: Any] {
        guard let rawNewPath = body["newPath"] as? String,
              !rawNewPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return errorPayload(code: "EINVAL", message: "Missing required 'newPath' field for rename.")
        }

        if Self.looksLikeOmpConfigTarget(rawNewPath, ompConfigRoot: ompConfigRoot) {
            _ = try? ensureOmpConfigRoot()
        }

        guard let destination = containment.resolve(rawNewPath, worktreeRoot: worktreeRoot) else {
            return errorPayload(code: "EACCES", message: "Destination path '\(rawNewPath)' denied by VFS containment.", denied: true)
        }

        if isSensitiveTarget(destination, worktreeRoot: worktreeRoot) {
            return errorPayload(
                code: "EACCES",
                message: "Destination sensitive file '\(destination.url.lastPathComponent)' is denied.",
                denied: true,
                extra: ["sensitive": true]
            )
        }

        if destination.rootKind == .worktree && !canMutateWorktree {
            return errorPayload(
                code: "EACCES",
                message: "Worktree mutation is not permitted when canMutateWorktree is false.",
                denied: true
            )
        }

        if isRootDirectory(source.url, worktreeRoot: worktreeRoot) {
            return errorPayload(code: "EACCES", message: "Cannot rename root directory.", denied: true)
        }

        var srcStat = stat()
        guard lstat(source.url.path, &srcStat) == 0 else {
            return posixErrorPayload(errnoCode: errno, path: source.url.path)
        }

        let dstParent = destination.url.deletingLastPathComponent()
        var parentStat = stat()
        guard stat(dstParent.path, &parentStat) == 0,
              (parentStat.st_mode & S_IFMT) == S_IFDIR
        else {
            return errorPayload(code: "ENOENT", message: "Destination parent directory does not exist.")
        }

        guard containment.resolve(rawNewPath, worktreeRoot: worktreeRoot) != nil else {
            return errorPayload(code: "EACCES", message: "Destination containment re-check failed.", denied: true)
        }

        guard Darwin.rename(source.url.path, destination.url.path) == 0 else {
            return posixErrorPayload(errnoCode: errno, path: source.url.path)
        }

        var mutated: [String] = []
        var mutatedOmpConfigs: [String] = []
        if source.rootKind == .worktree {
            mutated.append(source.url.path)
        } else if source.rootKind == .ompConfig {
            mutatedOmpConfigs.append(source.url.path)
        }
        if destination.rootKind == .worktree {
            mutated.append(destination.url.path)
        } else if destination.rootKind == .ompConfig {
            mutatedOmpConfigs.append(destination.url.path)
        }
        if !mutated.isEmpty {
            recordWorkspaceMutation(mutated)
        }
        if !mutatedOmpConfigs.isEmpty {
            recordOmpConfigMutation(mutatedOmpConfigs)
        }

        return [
            "ok": true,
            "oldPath": source.url.path,
            "newPath": destination.url.path,
        ]
    }

    private func performAsyncRm(
        body: [String: Any],
        resolved: OmpPathContainment.ResolvedTarget,
        worktreeRoot: String
    ) -> [String: Any] {
        if isRootDirectory(resolved.url, worktreeRoot: worktreeRoot) {
            return errorPayload(code: "EACCES", message: "Cannot delete root directory.", denied: true)
        }

        let recursive = (body["recursive"] as? Bool) ?? false
        let force = (body["force"] as? Bool) ?? false

        var st = stat()
        if lstat(resolved.url.path, &st) != 0 {
            if errno == ENOENT && force {
                return ["ok": true]
            }
            return posixErrorPayload(errnoCode: errno, path: resolved.url.path)
        }

        if (st.st_mode & S_IFMT) == S_IFLNK {
            guard Darwin.unlink(resolved.url.path) == 0 else {
                return posixErrorPayload(errnoCode: errno, path: resolved.url.path)
            }
            if resolved.rootKind == .worktree {
                recordWorkspaceMutation([resolved.url.path])
            } else if resolved.rootKind == .ompConfig {
                recordOmpConfigMutation([resolved.url.path])
            }
            return ["ok": true]
        }

        if (st.st_mode & S_IFMT) == S_IFDIR && !recursive {
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: resolved.url.path)) ?? []
            if !contents.isEmpty {
                return errorPayload(code: "ENOTEMPTY", message: "Directory is not empty; pass recursive=true to remove.")
            }
        }

        do {
            try FileManager.default.removeItem(at: resolved.url)
            if resolved.rootKind == .worktree {
                recordWorkspaceMutation([resolved.url.path])
            } else if resolved.rootKind == .ompConfig {
                recordOmpConfigMutation([resolved.url.path])
            }
            return ["ok": true]
        } catch {
            return errorPayload(code: "EIO", message: error.localizedDescription)
        }
    }

    private func recordWorkspaceMutation(_ paths: [String]) {
        let cleaned = paths.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }

        mutationLock.withLock {
            guard _onFilesMutated != nil else { return }
            for path in cleaned where !pendingMutatedPathSet.contains(path) {
                pendingMutatedPathSet.insert(path)
                pendingMutatedPaths.append(path)
            }
            mutationDebounceWorkItem?.cancel()
            mutationDebounceGeneration &+= 1
            let gen = mutationDebounceGeneration
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let (callback, batch): ((@Sendable ([String]) -> Void)?, [String]) = self.mutationLock.withLock {
                    guard gen == self.mutationDebounceGeneration else {
                        return (nil, [])
                    }
                    let cb = self._onFilesMutated
                    let items = self.pendingMutatedPaths
                    self.pendingMutatedPaths.removeAll()
                    self.pendingMutatedPathSet.removeAll()
                    self.mutationDebounceWorkItem = nil
                    return (cb, items)
                }
                if !batch.isEmpty {
                    callback?(batch)
                }
            }
            mutationDebounceWorkItem = workItem
            mutationDebounceQueue.asyncAfter(deadline: .now() + .milliseconds(150), execute: workItem)
        }
    }

    private func recordOmpConfigMutation(_ paths: [String]) {
        let cleaned = paths.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return }

        let sessionsRoot = ompConfigRoot.appendingPathComponent("agent/sessions", isDirectory: true)
        var configPaths: [String] = []
        var hasSessionMutation = false
        for path in cleaned {
            if OmpPathContainment.isPath(URL(fileURLWithPath: path), insideDirectory: sessionsRoot) {
                hasSessionMutation = true
            } else {
                configPaths.append(path)
            }
        }

        if hasSessionMutation {
            recordOmpSessionsMutation()
        }

        guard !configPaths.isEmpty else { return }

        mutationLock.withLock {
            guard _onOmpConfigMutated != nil else { return }
            for path in configPaths where !pendingOmpConfigPathSet.contains(path) {
                pendingOmpConfigPathSet.insert(path)
                pendingOmpConfigPaths.append(path)
            }
            ompConfigDebounceWorkItem?.cancel()
            ompConfigDebounceGeneration &+= 1
            let gen = ompConfigDebounceGeneration
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let (callback, batch): ((@Sendable ([String]) -> Void)?, [String]) = self.mutationLock.withLock {
                    guard gen == self.ompConfigDebounceGeneration else {
                        return (nil, [])
                    }
                    let cb = self._onOmpConfigMutated
                    let items = self.pendingOmpConfigPaths
                    self.pendingOmpConfigPaths.removeAll()
                    self.pendingOmpConfigPathSet.removeAll()
                    self.ompConfigDebounceWorkItem = nil
                    return (cb, items)
                }
                if !batch.isEmpty {
                    callback?(batch)
                }
            }
            ompConfigDebounceWorkItem = workItem
            mutationDebounceQueue.asyncAfter(deadline: .now() + .milliseconds(150), execute: workItem)
        }
    }

    private func recordOmpSessionsMutation() {
        mutationLock.withLock {
            guard _onOmpSessionsMutated != nil else { return }
            ompSessionsDebounceWorkItem?.cancel()
            ompSessionsDebounceGeneration &+= 1
            let gen = ompSessionsDebounceGeneration
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let callback: (@Sendable () -> Void)? = self.mutationLock.withLock {
                    guard gen == self.ompSessionsDebounceGeneration else {
                        return nil
                    }
                    self.ompSessionsDebounceWorkItem = nil
                    return self._onOmpSessionsMutated
                }
                callback?()
            }
            ompSessionsDebounceWorkItem = workItem
            mutationDebounceQueue.asyncAfter(deadline: .now() + .milliseconds(300), execute: workItem)
        }
    }

    // MARK: - Hydration Helpers

    private func collectPriorityRepoConfigs(
        under worktree: URL,
        worktreeRoot: String,
        into entries: inout [[String: Any]],
        seenPaths: inout Set<String>
    ) {
        let fm = FileManager.default
        for filename in Self.repoRootConfigFilenames.sorted() {
            if entries.count >= Self.maxHydratedEntries { return }
            let fileURL = worktree.appendingPathComponent(filename, isDirectory: false)
            guard fm.fileExists(atPath: fileURL.path),
                  let resolved = containment.resolve(fileURL.path, worktreeRoot: worktreeRoot),
                  resolved.rootKind == .worktree,
                  !isSensitiveTarget(resolved, worktreeRoot: worktreeRoot),
                  !seenPaths.contains(resolved.url.path)
            else {
                continue
            }
            if let entry = buildHydrationEntry(
                for: resolved.url,
                relativeTo: worktree,
                rootKind: .worktree,
                includeContent: true
            ) {
                seenPaths.insert(resolved.url.path)
                entries.append(entry)
            }
        }

        for configDirName in [".omp", ".pi"] {
            if entries.count >= Self.maxHydratedEntries { return }
            let dirURL = worktree.appendingPathComponent(configDirName, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dirURL.path, isDirectory: &isDir),
                  isDir.boolValue,
                  containment.resolve(dirURL.path, worktreeRoot: worktreeRoot) != nil
            else {
                continue
            }
            collectHydrationEntries(
                under: dirURL,
                relativeRoot: worktree,
                rootKind: .worktree,
                worktreeRoot: worktreeRoot,
                hydrateAllConfigExtensions: false,
                forceContentHydration: true,
                into: &entries,
                seenPaths: &seenPaths
            )
        }
    }

    private func collectHydrationEntries(
        under root: URL,
        relativeRoot: URL? = nil,
        rootKind: OmpPathContainment.RootKind,
        worktreeRoot: String,
        hydrateAllConfigExtensions: Bool,
        forceContentHydration: Bool = false,
        into entries: inout [[String: Any]],
        seenPaths: inout Set<String>
    ) {
        let baseRoot = relativeRoot ?? root
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) else {
            return
        }

        for case let itemURL as URL in enumerator {
            if entries.count >= Self.maxHydratedEntries {
                enumerator.skipDescendants()
                break
            }

            let name = itemURL.lastPathComponent
            if Self.excludedDirectoryNames.contains(name) {
                enumerator.skipDescendants()
                continue
            }

            let relPath = relativePath(of: itemURL, base: baseRoot)
            if relPath == ".git/objects" || relPath.hasPrefix(".git/objects/") {
                enumerator.skipDescendants()
                continue
            }

            // Skip symlinks that escape the allowed root.
            if isSymlinkAt(itemURL.path) {
                guard let resolved = containment.resolve(itemURL.path, worktreeRoot: worktreeRoot),
                      resolved.rootKind == rootKind
                else {
                    enumerator.skipDescendants()
                    continue
                }
            }

            guard let resolved = containment.resolve(itemURL.path, worktreeRoot: worktreeRoot),
                  resolved.rootKind == rootKind
            else {
                enumerator.skipDescendants()
                continue
            }

            if seenPaths.contains(resolved.url.path) {
                continue
            }

            let sensitive = isSensitiveTarget(resolved, worktreeRoot: worktreeRoot)
            let shouldHydrateContent: Bool
            if sensitive {
                shouldHydrateContent = false
            } else if forceContentHydration {
                shouldHydrateContent = true
            } else if hydrateAllConfigExtensions {
                shouldHydrateContent = Self.ompConfigHydratedExtensions.contains(resolved.url.pathExtension.lowercased())
            } else {
                shouldHydrateContent = Self.isHydratedRepoConfig(relativePath: relPath)
            }

            if let entry = buildHydrationEntry(
                for: resolved.url,
                relativeTo: baseRoot,
                rootKind: rootKind,
                includeContent: shouldHydrateContent
            ) {
                seenPaths.insert(resolved.url.path)
                entries.append(entry)
            }
        }
    }

    private func buildHydrationEntry(
        for url: URL,
        relativeTo baseRoot: URL,
        rootKind: OmpPathContainment.RootKind,
        includeContent: Bool
    ) -> [String: Any]? {
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            return nil
        }

        let isDir = (st.st_mode & S_IFMT) == S_IFDIR
        let isFile = (st.st_mode & S_IFMT) == S_IFREG
        let size = Int64(st.st_size)
        let mtimeMs = Double(st.st_mtimespec.tv_sec) * 1000.0 + Double(st.st_mtimespec.tv_nsec) / 1_000_000.0

        var entry: [String: Any] = [
            "path": url.path,
            "relativePath": relativePath(of: url, base: baseRoot),
            "rootKind": rootKind == .ompConfig ? "ompConfig" : "worktree",
            "isDirectory": isDir,
            "size": size,
            "mtimeMs": mtimeMs,
        ]

        if includeContent, isFile, size <= Int64(Self.maxHydratedConfigBytes),
           let data = try? Data(contentsOf: url),
           data.count <= Self.maxHydratedConfigBytes
        {
            entry["contentBase64"] = data.base64EncodedString()
        }

        return entry
    }

    // MARK: - Private Utilities

    private func isSensitiveTarget(_ resolved: OmpPathContainment.ResolvedTarget, worktreeRoot: String) -> Bool {
        if resolved.rootKind == .worktree,
           let canonicalWorktree = containment.canonicalizeAllowedWorktreeRoot(worktreeRoot)
        {
            let relTarget = relativePath(of: resolved.url, base: canonicalWorktree)
            let evaluation = permissionPolicy.evaluate(
                ACPActionDescriptor(toolKind: .readFile, targetPath: relTarget),
                worktreeRoot: canonicalWorktree.path
            )
            switch evaluation.decision {
            case .requireUserConfirmation, .deny:
                return true
            case .autoApprove:
                return false
            }
        }

        // Apply the same sensitive-filename check under ompConfigRoot as defense-in-depth.
        return Self.isSensitiveFilename(resolved.url.lastPathComponent)
    }

    private static func isSensitiveFilename(_ filename: String) -> Bool {
        let lower = filename.lowercased()
        return lower == ".env"
            || lower.hasPrefix(".env.")
            || lower.hasSuffix(".pem")
            || lower.hasSuffix(".key")
            || lower.hasPrefix("id_ed25519")
            || lower.hasPrefix("id_rsa")
    }

    private func isRootDirectory(_ candidate: URL, worktreeRoot: String) -> Bool {
        let candNorm = Self.normalizeAliasPath(candidate.path).lowercased()
        if candNorm == Self.normalizeAliasPath(containment.ompConfigRoot.path).lowercased() {
            return true
        }
        if let canonicalWorktree = containment.canonicalizeAllowedWorktreeRoot(worktreeRoot),
           candNorm == Self.normalizeAliasPath(canonicalWorktree.path).lowercased()
        {
            return true
        }
        return false
    }

    private static func looksLikeOmpConfigTarget(_ rawPath: String, ompConfigRoot: URL) -> Bool {
        guard rawPath.hasPrefix("/") else { return false }
        let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL
        return OmpPathContainment.isPath(standardized, insideDirectory: ompConfigRoot)
    }

    private static func isHydratedRepoConfig(relativePath: String) -> Bool {
        if repoRootConfigFilenames.contains(relativePath) {
            return true
        }
        return relativePath.hasPrefix(".omp/") || relativePath.hasPrefix(".pi/")
    }

    private func relativePath(of url: URL, base: URL) -> String {
        let urlNorm = Self.normalizeAliasPath(url.path)
        let baseNorm = Self.normalizeAliasPath(base.path)
        let urlPath = urlNorm.count > 1 && urlNorm.hasSuffix("/") ? String(urlNorm.dropLast()) : urlNorm
        let baseTrimmed = baseNorm.count > 1 && baseNorm.hasSuffix("/") ? String(baseNorm.dropLast()) : baseNorm
        if urlPath == baseTrimmed || urlPath.lowercased() == baseTrimmed.lowercased() {
            return "."
        }
        let basePath = baseTrimmed.hasSuffix("/") ? baseTrimmed : baseTrimmed + "/"
        if urlPath.hasPrefix(basePath) {
            return String(urlPath.dropFirst(basePath.count))
        }
        if urlPath.lowercased().hasPrefix(basePath.lowercased()) {
            return String(urlPath.dropFirst(basePath.count))
        }
        return url.lastPathComponent
    }

    private static func normalizeAliasPath(_ path: String) -> String {
        for alias in ["/private/var", "/private/tmp", "/private/etc"] {
            if path == alias || path.hasPrefix(alias + "/") {
                return String(path.dropFirst("/private".count))
            }
        }
        return path
    }

    private func isSymlinkAt(_ path: String) -> Bool {
        var lst = stat()
        guard lstat(path, &lst) == 0 else { return false }
        return (lst.st_mode & S_IFMT) == S_IFLNK
    }

    private func statDictionary(from st: stat, isSymlink: Bool) -> [String: Any] {
        let modeType = st.st_mode & S_IFMT
        let kind: String
        if isSymlink || modeType == S_IFLNK {
            kind = "symlink"
        } else if modeType == S_IFDIR {
            kind = "dir"
        } else {
            kind = "file"
        }
        let mtimeMs = Double(st.st_mtimespec.tv_sec) * 1000.0 + Double(st.st_mtimespec.tv_nsec) / 1_000_000.0
        let ctimeMs = Double(st.st_ctimespec.tv_sec) * 1000.0 + Double(st.st_ctimespec.tv_nsec) / 1_000_000.0
        let atimeMs = Double(st.st_atimespec.tv_sec) * 1000.0 + Double(st.st_atimespec.tv_nsec) / 1_000_000.0
        return [
            "kind": kind,
            "isFile": modeType == S_IFREG,
            "isDirectory": modeType == S_IFDIR,
            "isSymbolicLink": isSymlink,
            "size": Int64(st.st_size),
            "mode": Int(st.st_mode),
            "mtimeMs": mtimeMs,
            "ctimeMs": ctimeMs,
            "atimeMs": atimeMs,
        ]
    }

    private func jsonResponse(status: Int, payload: [String: Any]) -> (status: Int, data: Data, mime: String) {
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
        return (status: status, data: data, mime: "application/json; charset=utf-8")
    }

    private func posixErrorResponse(errnoCode: Int32, path: String) -> (status: Int, data: Data, mime: String) {
        let status: Int
        let code: String
        switch errnoCode {
        case ENOENT, ENOTDIR:
            status = 404
            code = errnoCode == ENOTDIR ? "ENOTDIR" : "ENOENT"
        case EACCES, EPERM:
            status = 403
            code = "EACCES"
        default:
            status = 500
            code = "EIO"
        }
        let message = String(cString: strerror(errnoCode))
        return jsonResponse(status: status, payload: ["code": code, "error": "\(code): \(message) (\(path))"])
    }

    private func posixErrorPayload(errnoCode: Int32, path: String) -> [String: Any] {
        let code: String
        switch errnoCode {
        case ENOENT: code = "ENOENT"
        case ENOTDIR: code = "ENOTDIR"
        case EACCES, EPERM: code = "EACCES"
        case EEXIST: code = "EEXIST"
        case EISDIR: code = "EISDIR"
        case ENOTEMPTY: code = "ENOTEMPTY"
        default: code = "EIO"
        }
        let message = String(cString: strerror(errnoCode))
        return errorPayload(code: code, message: "\(code): \(message) (\(path))", denied: code == "EACCES")
    }

    private func errorPayload(
        code: String,
        message: String,
        denied: Bool = false,
        extra: [String: Any] = [:]
    ) -> [String: Any] {
        var result: [String: Any] = [
            "ok": false,
            "code": code,
            "error": message,
        ]
        if denied {
            result["denied"] = true
        }
        for (key, value) in extra {
            result[key] = value
        }
        return result
    }

    private func decodeSyncJSONResult(
        _ syncResult: (status: Int, data: Data, mime: String),
        mergeOK: Bool
    ) -> [String: Any] {
        var dict = (try? JSONSerialization.jsonObject(with: syncResult.data) as? [String: Any]) ?? [:]
        dict["ok"] = mergeOK
        if !mergeOK && syncResult.status == 403 {
            dict["denied"] = true
        }
        return dict
    }
}
