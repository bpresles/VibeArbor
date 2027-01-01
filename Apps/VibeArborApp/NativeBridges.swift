import Darwin
import Foundation
import VibeArborContracts
import VibeArborCore
import VibeArborGitFFI
import VibeArborShellFFI

public struct GitExecOutput: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let wantsPager: Bool

    public init(exitCode: Int32, stdout: String, stderr: String, wantsPager: Bool) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.wantsPager = wantsPager
    }
}

/// Fast in-process Git service backed by `VibeArborGitFFI` (`git2` / `gix` static XCFramework)
/// for UI status, diffs, and worktree inspection.
public struct NativeGitService: Sendable {
    private static let knownHostsLock = NSLock()
    private nonisolated(unsafe) static var knownHostsConfigured = false
    private static let cliQueue = DispatchQueue(label: "app.vibearbor.ios.native-git-cli", qos: .userInitiated)

    public init() {}

    public static func configureKnownHostsPathIfNeeded() {
        knownHostsLock.lock()
        defer { knownHostsLock.unlock() }
        guard !knownHostsConfigured else { return }

        let fm = FileManager.default
        let baseURL = fm.containerURL(forSecurityApplicationGroupIdentifier: "group.app.vibearbor.ios")
            ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dbDir = baseURL
            .appendingPathComponent("VibeArborInternal.noindex", isDirectory: true)
            .appendingPathComponent("db", isDirectory: true)
        try? fm.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let knownHostsURL = dbDir.appendingPathComponent("known_hosts", isDirectory: false)
        setenv("VIBEARBOR_SSH_KNOWN_HOSTS", knownHostsURL.path, 1)
        knownHostsConfigured = true
    }

    public static func configureKnownHostsPath(appGroupContainer: AppGroupContainer) {
        knownHostsLock.lock()
        defer { knownHostsLock.unlock() }

        let fm = FileManager.default
        let dbDir = appGroupContainer.layoutURLs().db
        try? fm.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let knownHostsURL = dbDir.appendingPathComponent("known_hosts", isDirectory: false)
        setenv("VIBEARBOR_SSH_KNOWN_HOSTS", knownHostsURL.path, 1)
        knownHostsConfigured = true
    }

    public func version() -> String {
        String(cString: vibearbor_git_version())
    }

    public func status(repoPath: String) -> Result<GitRepoStatus, Error> {
        let raw = repoPath.withCString { pathPtr in
            vibearbor_git_status_json(pathPtr)
        }
        defer { vibearbor_git_result_free(raw) }
        return decodeJSONResult(raw, as: GitRepoStatus.self)
    }

    public func diff(repoPath: String, filePath: String? = nil) -> Result<[GitDiffEntry], Error> {
        let raw: VibeArborGitResult = repoPath.withCString { repoPtr in
            if let filePath {
                return filePath.withCString { filePtr in
                    vibearbor_git_diff_json(repoPtr, filePtr)
                }
            } else {
                return vibearbor_git_diff_json(repoPtr, nil)
            }
        }
        defer { vibearbor_git_result_free(raw) }
        return decodeJSONResult(raw, as: [GitDiffEntry].self)
    }

    public func worktreeList(repoPath: String) -> Result<[GitWorktreeInfo], Error> {
        let raw = repoPath.withCString { pathPtr in
            vibearbor_git_worktree_list_json(pathPtr)
        }
        defer { vibearbor_git_result_free(raw) }
        return decodeJSONResult(raw, as: [GitWorktreeInfo].self)
    }

    public func refs(repoPath: String) -> Result<GitRefsSnapshot, Error> {
        let raw = repoPath.withCString { pathPtr in
            vibearbor_git_refs_json(pathPtr)
        }
        defer { vibearbor_git_result_free(raw) }
        return decodeJSONResult(raw, as: GitRefsSnapshot.self)
    }

    public func logGraph(
        repoPath: String,
        refFilter: String? = nil,
        allRefs: Bool = true,
        sortMode: GitCommitSortMode = .topological,
        skip: Int = 0,
        limit: Int = 100
    ) -> Result<GitCommitPage, Error> {
        let clampedSkip = UInt32(clamping: max(0, skip))
        let clampedLimit = UInt32(clamping: max(1, limit))
        let raw: VibeArborGitResult = repoPath.withCString { repoPtr in
            Self.withOptionalCString(refFilter) { refPtr in
                vibearbor_git_log_graph_json(
                    repoPtr,
                    refPtr,
                    allRefs ? 1 : 0,
                    sortMode.rawValue,
                    clampedSkip,
                    clampedLimit
                )
            }
        }
        defer { vibearbor_git_result_free(raw) }
        return decodeJSONResult(raw, as: GitCommitPage.self)
    }

    public func logGraph(
        repoPath: String,
        query: GitHistoryQuery
    ) -> Result<GitCommitPage, Error> {
        logGraph(
            repoPath: repoPath,
            refFilter: query.refFilter,
            allRefs: query.allRefs,
            sortMode: query.sortMode,
            skip: query.skip,
            limit: query.limit
        )
    }

    public func commitDetail(
        repoPath: String,
        oid: String,
        parentIndex: Int = 0
    ) -> Result<GitCommitDetail, Error> {
        guard parentIndex >= 0 else {
            return .failure(NativeGitError.commandFailed(code: 1, stderr: "parentIndex must be >= 0"))
        }
        let clampedParentIndex = UInt32(clamping: parentIndex)
        let raw: VibeArborGitResult = repoPath.withCString { repoPtr in
            oid.withCString { oidPtr in
                vibearbor_git_commit_detail_json(repoPtr, oidPtr, clampedParentIndex)
            }
        }
        defer { vibearbor_git_result_free(raw) }
        return decodeJSONResult(raw, as: GitCommitDetail.self)
    }

    public func refsAsync(repoPath: String) async -> Result<GitRefsSnapshot, Error> {
        await withCheckedContinuation { continuation in
            Self.cliQueue.async {
                continuation.resume(returning: self.refs(repoPath: repoPath))
            }
        }
    }

    public func logGraphAsync(
        repoPath: String,
        query: GitHistoryQuery
    ) async -> Result<GitCommitPage, Error> {
        await withCheckedContinuation { continuation in
            Self.cliQueue.async {
                continuation.resume(returning: self.logGraph(repoPath: repoPath, query: query))
            }
        }
    }

    public func logGraphAsync(
        repoPath: String,
        refFilter: String? = nil,
        allRefs: Bool = true,
        sortMode: GitCommitSortMode = .topological,
        skip: Int = 0,
        limit: Int = 100
    ) async -> Result<GitCommitPage, Error> {
        await withCheckedContinuation { continuation in
            Self.cliQueue.async {
                continuation.resume(
                    returning: self.logGraph(
                        repoPath: repoPath,
                        refFilter: refFilter,
                        allRefs: allRefs,
                        sortMode: sortMode,
                        skip: skip,
                        limit: limit
                    )
                )
            }
        }
    }

    public func commitDetailAsync(
        repoPath: String,
        oid: String,
        parentIndex: Int = 0
    ) async -> Result<GitCommitDetail, Error> {
        await withCheckedContinuation { continuation in
            Self.cliQueue.async {
                continuation.resume(
                    returning: self.commitDetail(
                        repoPath: repoPath,
                        oid: oid,
                        parentIndex: parentIndex
                    )
                )
            }
        }
    }

    public func worktreeAdd(
        repoPath: String,
        name: String,
        worktreePath: String,
        branch: String,
        createBranch: Bool
    ) -> GitCommandOutput {
        let raw = repoPath.withCString { repoPtr in
            name.withCString { namePtr in
                worktreePath.withCString { wtPtr in
                    branch.withCString { branchPtr in
                        vibearbor_git_worktree_add(repoPtr, namePtr, wtPtr, branchPtr, createBranch ? 1 : 0)
                    }
                }
            }
        }
        defer { vibearbor_git_result_free(raw) }
        return GitCommandOutput(
            exitCode: raw.exit_code,
            stdout: raw.stdout_utf8.map { String(cString: $0) } ?? "",
            stderr: raw.stderr_utf8.map { String(cString: $0) } ?? ""
        )
    }

    public func worktreeRemove(repoPath: String, name: String, force: Bool = false) -> GitCommandOutput {
        let raw = repoPath.withCString { repoPtr in
            name.withCString { namePtr in
                vibearbor_git_worktree_remove(repoPtr, namePtr, force ? 1 : 0)
            }
        }
        defer { vibearbor_git_result_free(raw) }
        return GitCommandOutput(
            exitCode: raw.exit_code,
            stdout: raw.stdout_utf8.map { String(cString: $0) } ?? "",
            stderr: raw.stderr_utf8.map { String(cString: $0) } ?? ""
        )
    }

    public func runCLI(
        argv: [String],
        cwd: String,
        sshPrivateKeyPEM: String? = nil,
        sshPublicKey: String? = nil,
        httpsUsername: String? = nil,
        httpsToken: String? = nil
    ) -> GitCommandOutput {
        let raw: VibeArborGitResult = Self.withPreparedCLIInputs(
            argv: argv,
            cwd: cwd,
            sshPrivateKeyPEM: sshPrivateKeyPEM,
            sshPublicKey: sshPublicKey,
            httpsUsername: httpsUsername,
            httpsToken: httpsToken
        ) { argc, argvPtr, cwdPtr, sshPrivPtr, sshPubPtr, httpsUserPtr, httpsTokenPtr in
            vibearbor_git_cli_exec(
                argc,
                argvPtr,
                cwdPtr,
                sshPrivPtr,
                sshPubPtr,
                httpsUserPtr,
                httpsTokenPtr
            )
        }
        defer { vibearbor_git_result_free(raw) }
        return GitCommandOutput(
            exitCode: raw.exit_code,
            stdout: raw.stdout_utf8.map { String(cString: $0) } ?? "",
            stderr: raw.stderr_utf8.map { String(cString: $0) } ?? ""
        )
    }

    public func runCLIEx(
        argv: [String],
        cwd: String,
        sshPrivateKeyPEM: String? = nil,
        sshPublicKey: String? = nil,
        httpsUsername: String? = nil,
        httpsToken: String? = nil,
        stdoutIsTTY: Bool = false,
        noColor: Bool = false,
        termCols: UInt16 = 80,
        pagerPolicy: UInt8 = 0
    ) -> GitExecOutput {
        let raw: VibeArborGitExecResult = Self.withPreparedCLIInputs(
            argv: argv,
            cwd: cwd,
            sshPrivateKeyPEM: sshPrivateKeyPEM,
            sshPublicKey: sshPublicKey,
            httpsUsername: httpsUsername,
            httpsToken: httpsToken
        ) { argc, argvPtr, cwdPtr, sshPrivPtr, sshPubPtr, httpsUserPtr, httpsTokenPtr in
            vibearbor_git_cli_exec_ex(
                argc,
                argvPtr,
                cwdPtr,
                sshPrivPtr,
                sshPubPtr,
                httpsUserPtr,
                httpsTokenPtr,
                stdoutIsTTY ? 1 : 0,
                noColor ? 1 : 0,
                termCols,
                pagerPolicy
            )
        }
        defer { vibearbor_git_exec_result_free(raw) }
        return GitExecOutput(
            exitCode: raw.exit_code,
            stdout: raw.stdout_utf8.map { String(cString: $0) } ?? "",
            stderr: raw.stderr_utf8.map { String(cString: $0) } ?? "",
            wantsPager: raw.wants_pager != 0
        )
    }

    public func runCLIAsync(
        argv: [String],
        cwd: String,
        sshPrivateKeyPEM: String? = nil,
        sshPublicKey: String? = nil,
        httpsUsername: String? = nil,
        httpsToken: String? = nil
    ) async -> GitCommandOutput {
        await withCheckedContinuation { continuation in
            Self.cliQueue.async {
                let output = self.runCLI(
                    argv: argv,
                    cwd: cwd,
                    sshPrivateKeyPEM: sshPrivateKeyPEM,
                    sshPublicKey: sshPublicKey,
                    httpsUsername: httpsUsername,
                    httpsToken: httpsToken
                )
                continuation.resume(returning: output)
            }
        }
    }

    public func runCLIAsyncEx(
        argv: [String],
        cwd: String,
        sshPrivateKeyPEM: String? = nil,
        sshPublicKey: String? = nil,
        httpsUsername: String? = nil,
        httpsToken: String? = nil,
        stdoutIsTTY: Bool = false,
        noColor: Bool = false,
        termCols: UInt16 = 80,
        pagerPolicy: UInt8 = 0
    ) async -> GitExecOutput {
        await withCheckedContinuation { continuation in
            Self.cliQueue.async {
                let output = self.runCLIEx(
                    argv: argv,
                    cwd: cwd,
                    sshPrivateKeyPEM: sshPrivateKeyPEM,
                    sshPublicKey: sshPublicKey,
                    httpsUsername: httpsUsername,
                    httpsToken: httpsToken,
                    stdoutIsTTY: stdoutIsTTY,
                    noColor: noColor,
                    termCols: termCols,
                    pagerPolicy: pagerPolicy
                )
                continuation.resume(returning: output)
            }
        }
    }

    private static func withPreparedCLIInputs<R>(
        argv: [String],
        cwd: String,
        sshPrivateKeyPEM: String?,
        sshPublicKey: String?,
        httpsUsername: String?,
        httpsToken: String?,
        _ body: (
            Int32,
            UnsafePointer<UnsafePointer<CChar>>,
            UnsafePointer<CChar>,
            UnsafePointer<CChar>?,
            UnsafePointer<CChar>?,
            UnsafePointer<CChar>?,
            UnsafePointer<CChar>?
        ) -> R
    ) -> R {
        configureKnownHostsPathIfNeeded()
        let duplicatedArgs: [UnsafeMutablePointer<CChar>] = argv.compactMap { strdup($0) }
        defer {
            for ptr in duplicatedArgs {
                free(ptr)
            }
        }

        let constArgs: [UnsafePointer<CChar>] = duplicatedArgs.map { UnsafePointer($0) }
        return withOptionalCString(sshPrivateKeyPEM) { sshPrivPtr in
            withOptionalCString(sshPublicKey) { sshPubPtr in
                withOptionalCString(httpsUsername) { httpsUserPtr in
                    withOptionalCString(httpsToken) { httpsTokenPtr in
                        cwd.withCString { cwdPtr in
                            if constArgs.isEmpty {
                                return "".withCString { emptyCString in
                                    var dummyArg: UnsafePointer<CChar> = emptyCString
                                    return withUnsafePointer(to: &dummyArg) { argvPtr in
                                        body(
                                            0,
                                            argvPtr,
                                            cwdPtr,
                                            sshPrivPtr,
                                            sshPubPtr,
                                            httpsUserPtr,
                                            httpsTokenPtr
                                        )
                                    }
                                }
                            }
                            return constArgs.withUnsafeBufferPointer { buffer in
                                body(
                                    Int32(constArgs.count),
                                    buffer.baseAddress!,
                                    cwdPtr,
                                    sshPrivPtr,
                                    sshPubPtr,
                                    httpsUserPtr,
                                    httpsTokenPtr
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    private static func withOptionalCString<R>(
        _ value: String?,
        _ body: (UnsafePointer<CChar>?) -> R
    ) -> R {
        if let value {
            return value.withCString { ptr in
                body(ptr)
            }
        }
        return body(nil)
    }

    public func listBranches(repoPath: String) -> Result<[GitBranchOption], Error> {
        let branchOutput = runCLI(argv: ["branch", "-a"], cwd: repoPath)
        guard branchOutput.exitCode == 0 else {
            return .failure(NativeGitError.commandFailed(code: branchOutput.exitCode, stderr: branchOutput.stderr))
        }

        let remoteOutput = runCLI(argv: ["remote"], cwd: repoPath)
        let knownRemotes: [String] = if remoteOutput.exitCode == 0 {
            remoteOutput.stdout
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        } else {
            []
        }

        let checkedOutBranches: Set<String>
        switch worktreeList(repoPath: repoPath) {
        case let .success(worktrees):
            checkedOutBranches = Set(
                worktrees
                    .compactMap(\.branch)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
        case .failure:
            checkedOutBranches = []
        }

        return .success(
            WorktreeBranchNaming.parseGitBranchAllOutput(
                branchOutput.stdout,
                checkedOutBranches: checkedOutBranches,
                knownRemotes: knownRemotes
            )
        )
    }

    private func decodeJSONResult<T: Decodable>(_ result: VibeArborGitResult, as type: T.Type) -> Result<T, Error> {
        let stdout = result.stdout_utf8.map { String(cString: $0) } ?? ""
        let stderr = result.stderr_utf8.map { String(cString: $0) } ?? ""
        guard result.exit_code == 0 else {
            return .failure(NativeGitError.commandFailed(code: result.exit_code, stderr: stderr))
        }
        do {
            let decoded = try JSONDecoder().decode(T.self, from: Data(stdout.utf8))
            return .success(decoded)
        } catch {
            return .failure(NativeGitError.decodingFailed(error.localizedDescription))
        }
    }
}

public enum NativeGitError: Error, LocalizedError, Sendable {
    case commandFailed(code: Int32, stderr: String)
    case decodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .commandFailed(code, stderr):
            return "Git FFI failed (exit \(code)): \(stderr)"
        case let .decodingFailed(detail):
            return "Failed to decode Git FFI JSON: \(detail)"
        }
    }
}

/// Embedded Rust shell bridge backed by `VibeArborShellFFI` (`vibearbor_shell_*`),
/// dispatching external commands (`git`, `bun`, `varbor`, `paradev`, `superset`) asynchronously without blocking `@MainActor`.
public final class NativeShellRuntimeBridge: ShellRuntimeBridge, @unchecked Sendable {
    private let evalQueue = DispatchQueue(label: "app.vibearbor.ios.shell-eval", qos: .userInitiated)
    private let handleLock = NSLock()
    private var handle: OpaquePointer?
    private let router: ExternalCommandRouting
    private var _initialCwd: String
    private var activeExternalTask: Task<Void, Never>?
    private var activeExternalSemaphore: DispatchSemaphore?
    private var activeStreamOutput: (@Sendable (String) -> Void)?
    private var wasInterrupted: Bool = false

    public init(
        initialCwd: String,
        sandboxRoot: String? = nil,
        environment: [String: String] = [:],
        router: ExternalCommandRouting
    ) {
        self._initialCwd = initialCwd
        self.router = router

        var mergedEnvironment = environment
        if let sandboxRoot, !sandboxRoot.isEmpty {
            mergedEnvironment["VIBEARBOR_SANDBOX_ROOT"] = sandboxRoot
        }

        let envJSON: String? = if mergedEnvironment.isEmpty {
            nil
        } else {
            (try? JSONEncoder().encode(mergedEnvironment)).flatMap { String(data: $0, encoding: .utf8) }
        }

        let contextPtr = Unmanaged.passUnretained(self).toOpaque()
        let createdHandle: OpaquePointer? = initialCwd.withCString { cwdPtr in
            if let envJSON {
                return envJSON.withCString { envPtr in
                    vibearbor_shell_create(cwdPtr, envPtr, nativeShellExternalCallback, contextPtr)
                }
            } else {
                return vibearbor_shell_create(cwdPtr, nil, nativeShellExternalCallback, contextPtr)
            }
        }
        self.handle = createdHandle
    }

    deinit {
        let state = handleLock.withLock { () -> (OpaquePointer?, Task<Void, Never>?, DispatchSemaphore?) in
            let current = handle
            handle = nil
            wasInterrupted = true
            activeStreamOutput = nil
            let task = activeExternalTask
            let semaphore = activeExternalSemaphore
            activeExternalTask = nil
            activeExternalSemaphore = nil
            return (current, task, semaphore)
        }
        state.1?.cancel()
        state.2?.signal()
        if let existing = state.0 {
            vibearbor_shell_destroy(existing)
        }
    }

    public func version() async -> String {
        String(cString: vibearbor_shell_version())
    }

    public func interrupt() async {
        let state = handleLock.withLock { () -> (OpaquePointer?, Task<Void, Never>?, DispatchSemaphore?) in
            wasInterrupted = true
            activeStreamOutput = nil
            return (handle, activeExternalTask, activeExternalSemaphore)
        }
        state.1?.cancel()
        state.2?.signal()
        if let currentHandle = state.0 {
            vibearbor_shell_interrupt(currentHandle)
        }
    }

    public func eval(_ commandLine: String) async -> ShellExecutionResult {
        await eval(commandLine, interactiveTTY: nil, onStreamOutput: nil)
    }

    public func eval(
        _ commandLine: String,
        onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> ShellExecutionResult {
        await eval(commandLine, interactiveTTY: nil, onStreamOutput: onStreamOutput)
    }

    public func eval(
        _ commandLine: String,
        interactiveTTY: TerminalSize?,
        onStreamOutput: (@Sendable (String) -> Void)?
    ) async -> ShellExecutionResult {
        await withCheckedContinuation { continuation in
            evalQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(
                        returning: ShellExecutionResult(
                            exitCode: 1,
                            stdout: "",
                            stderr: "Shell runtime deallocated.\n",
                            updatedCwd: "/"
                        )
                    )
                    return
                }

                let snapshot = self.handleLock.withLock { () -> (OpaquePointer?, String) in
                    self.wasInterrupted = false
                    self.activeStreamOutput = onStreamOutput
                    return (self.handle, self._initialCwd)
                }
                defer {
                    self.handleLock.withLock {
                        self.activeStreamOutput = nil
                    }
                }
                guard let currentHandle = snapshot.0 else {
                    continuation.resume(
                        returning: ShellExecutionResult(
                            exitCode: 1,
                            stdout: "",
                            stderr: "Shell runtime handle unavailable.\n",
                            updatedCwd: snapshot.1
                        )
                    )
                    return
                }

                let isTTY: UInt8 = interactiveTTY != nil ? 1 : 0
                let cols: UInt16 = interactiveTTY?.cols ?? 80
                let rows: UInt16 = interactiveTTY?.rows ?? 24
                let raw = commandLine.withCString { cmdPtr in
                    vibearbor_shell_eval_ex(currentHandle, cmdPtr, isTTY, cols, rows)
                }
                defer { vibearbor_shell_eval_result_ex_free(raw) }

                let fallbackCwd = self.handleLock.withLock { self._initialCwd }
                let stdout = raw.stdout_utf8.map { String(cString: $0) } ?? ""
                var stderr = raw.stderr_utf8.map { String(cString: $0) } ?? ""
                let updatedCwd = raw.cwd_utf8.map { String(cString: $0) } ?? fallbackCwd
                if !updatedCwd.isEmpty {
                    self.handleLock.withLock {
                        self._initialCwd = updatedCwd
                    }
                }
                var pagerRequest: ShellPagerRequest?
                if let ptr = raw.pager_json_utf8 {
                    let json = String(cString: ptr)
                    do {
                        pagerRequest = try JSONDecoder().decode(ShellPagerRequest.self, from: Data(json.utf8))
                    } catch {
                        let diag = "vibearbor-shell: failed to decode pager request: \(error.localizedDescription)\n"
                        if stderr.isEmpty {
                            stderr = diag
                        } else {
                            stderr += (stderr.hasSuffix("\n") ? "" : "\n") + diag
                        }
                    }
                }

                continuation.resume(
                    returning: ShellExecutionResult(
                        exitCode: raw.exit_code,
                        stdout: stdout,
                        stderr: stderr,
                        updatedCwd: updatedCwd,
                        pagerRequest: pagerRequest
                    )
                )
            }
        }
    }

    fileprivate func handleExternalCommand(
        argv: [String],
        cwd: String,
        stdin: String?
    ) -> (exitCode: Int32, stdout: String, stderr: String) {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ExternalResultBox()
        let router = self.router

        let alreadyInterrupted = handleLock.withLock { () -> Bool in
            if wasInterrupted {
                return true
            }
            activeExternalSemaphore = semaphore
            return false
        }
        if alreadyInterrupted {
            return (130, "", "Interrupted (^C)\n")
        }

        let (streamHandler, commandContext) = handleLock.withLock { () -> ((@Sendable (String) -> Void)?, ExternalCommandContext) in
            guard let currentHandle = handle else {
                return (nil, ExternalCommandContext())
            }
            let stream = (activeStreamOutput != nil && vibearbor_shell_external_allows_streaming(currentHandle) != 0)
                ? activeStreamOutput
                : nil
            let ctx = ExternalCommandContext(
                stdoutIsTTY: vibearbor_shell_external_stdout_is_tty(currentHandle) != 0,
                noColor: vibearbor_shell_external_no_color(currentHandle) != 0,
                termCols: vibearbor_shell_external_term_cols(currentHandle),
                pagerPolicy: vibearbor_shell_external_pager_policy(currentHandle)
            )
            return (stream, ctx)
        }
        let task = Task.detached(priority: .userInitiated) {
            let outcome = await router.executeExternalCommand(
                argv: argv,
                cwd: cwd,
                stdin: stdin,
                context: commandContext,
                onStreamOutput: streamHandler
            )
            if !Task.isCancelled {
                box.set(outcome)
            }
            semaphore.signal()
        }

        let cancelledBeforeStore = handleLock.withLock { () -> Bool in
            if wasInterrupted {
                return true
            }
            activeExternalTask = task
            return false
        }
        if cancelledBeforeStore {
            task.cancel()
            semaphore.signal()
        }

        semaphore.wait()

        let interrupted = handleLock.withLock { () -> Bool in
            activeExternalTask = nil
            activeExternalSemaphore = nil
            let flag = wasInterrupted
            wasInterrupted = false
            return flag
        }

        if interrupted {
            return (130, "", "Interrupted (^C)\n")
        }
        let outcome = box.get()
        if outcome.wantsPager {
            handleLock.withLock {
                if let currentHandle = handle {
                    vibearbor_shell_external_request_pager(currentHandle)
                }
            }
        }
        return (outcome.exitCode, outcome.stdout, outcome.stderr)
    }
}

private final class ExternalResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: ExternalCommandExecutionResult?

    func set(_ value: ExternalCommandExecutionResult) {
        lock.withLock {
            result = value
        }
    }

    func get() -> ExternalCommandExecutionResult {
        lock.withLock {
            result ?? ExternalCommandExecutionResult(exitCode: 130, stdout: "", stderr: "Interrupted (^C)\n", wantsPager: false)
        }
    }
}

private let nativeShellExternalCallback: VibeArborExternalCmdFn = { context, argc, argvPtr, cwdPtr, stdinPtr, outStdout, outStderr in
    guard let context else {
        outStdout.pointee = nil
        outStderr.pointee = "Missing shell bridge context.\n".withCString { vibearbor_shell_alloc_string($0) }
        return 1
    }

    let bridge = Unmanaged<NativeShellRuntimeBridge>.fromOpaque(context).takeUnretainedValue()
    var argv: [String] = []
    argv.reserveCapacity(Int(max(0, argc)))
    for index in 0..<Int(max(0, argc)) {
        let cString = argvPtr.advanced(by: index).pointee
        argv.append(String(cString: cString))
    }

    let cwd = String(cString: cwdPtr)
    let stdinText = stdinPtr.map { String(cString: $0) }
    let outcome = bridge.handleExternalCommand(argv: argv, cwd: cwd, stdin: stdinText)

    outStdout.pointee = outcome.stdout.isEmpty ? nil : outcome.stdout.withCString { vibearbor_shell_alloc_string($0) }
    outStderr.pointee = outcome.stderr.isEmpty ? nil : outcome.stderr.withCString { vibearbor_shell_alloc_string($0) }
    return outcome.exitCode
}

/// Native RTK (Rust Token Killer) output compressor backed by `VibeArborShellFFI` (`vibearbor_shell_rtk_*`),
/// syncing initial enabled state from `RTKPreferences` and falling back cleanly if FFI JSON decoding fails.
public final class NativeRTKOutputFilter: RTKOutputFiltering, @unchecked Sendable {
    private let fallback = FallbackRTKOutputFilter()

    public init(defaults: UserDefaults = .standard) {
        let preferredEnabled = RTKPreferences.isEnabled(defaults: defaults)
        setEnabled(preferredEnabled)
    }

    public func compress(
        command: String,
        output: String,
        maxChars: Int = RTKToolLimits.defaultMaxChars,
        forceEnable: Bool = false
    ) -> RTKCompressionResult {
        let clampedMaxChars: UInt32
        if maxChars <= 0 {
            clampedMaxChars = 0
        } else if maxChars > Int(UInt32.max) {
            clampedMaxChars = UInt32.max
        } else {
            clampedMaxChars = UInt32(maxChars)
        }

        let ptr: UnsafeMutablePointer<CChar>? = command.withCString { cmdPtr in
            output.withCString { outPtr in
                vibearbor_shell_rtk_compress(cmdPtr, outPtr, clampedMaxChars, forceEnable ? 1 : 0)
            }
        }
        guard let ptr else {
            return fallback.compress(
                command: command,
                output: output,
                maxChars: maxChars,
                forceEnable: forceEnable
            )
        }
        defer { vibearbor_shell_free_string(ptr) }

        let jsonString = String(cString: ptr)
        if let decoded = try? JSONDecoder().decode(RTKCompressionResult.self, from: Data(jsonString.utf8)) {
            return decoded
        }

        return fallback.compress(
            command: command,
            output: output,
            maxChars: maxChars,
            forceEnable: forceEnable
        )
    }

    public func isEnabled() -> Bool {
        vibearbor_shell_rtk_is_enabled() != 0
    }

    public func setEnabled(_ enabled: Bool) {
        vibearbor_shell_rtk_set_enabled(enabled ? 1 : 0)
        fallback.setEnabled(enabled)
    }

    public func setStatsPath(_ path: String?) {
        if let path, !path.isEmpty {
            path.withCString { pathPtr in
                vibearbor_shell_rtk_set_stats_path(pathPtr)
            }
        } else {
            vibearbor_shell_rtk_set_stats_path(nil)
        }
        fallback.setStatsPath(path)
    }

    public func stats() -> RTKStatsSnapshot {
        guard let ptr = vibearbor_shell_rtk_stats_json() else {
            return fallback.stats()
        }
        defer { vibearbor_shell_free_string(ptr) }

        let jsonString = String(cString: ptr)
        if let decoded = try? JSONDecoder().decode(RTKStatsSnapshot.self, from: Data(jsonString.utf8)) {
            return decoded
        }
        return fallback.stats()
    }
}

