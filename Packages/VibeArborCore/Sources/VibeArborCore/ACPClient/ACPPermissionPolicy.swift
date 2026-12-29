import Darwin
import Foundation
import VibeArborContracts

/// Normalized tool invocation metadata evaluated by `ACPPermissionPolicy`.
public struct ACPActionDescriptor: Sendable, Equatable {
    public let toolKind: ACPToolKind
    public let targetPath: String?
    public let commandLine: String?
    public let subAgentCount: Int
    public let host: String?

    public init(
        toolKind: ACPToolKind,
        targetPath: String? = nil,
        commandLine: String? = nil,
        subAgentCount: Int = 0,
        host: String? = nil
    ) {
        self.toolKind = toolKind
        self.targetPath = targetPath
        self.commandLine = commandLine
        self.subAgentCount = subAgentCount
        self.host = host
    }
}

/// Evaluation outcome combining `ACPPermissionDecision` with destructive severity and canonical path.
public struct ACPPolicyEvaluation: Sendable, Equatable {
    public let decision: ACPPermissionDecision
    public let isDestructive: Bool
    public let resolvedTargetPath: String?

    public init(
        decision: ACPPermissionDecision,
        isDestructive: Bool = false,
        resolvedTargetPath: String? = nil
    ) {
        self.decision = decision
        self.isDestructive = isDestructive
        self.resolvedTargetPath = resolvedTargetPath
    }
}

/// Deterministic security policy governing agent tool execution inside a workspace worktree.
public final class ACPPermissionPolicy: @unchecked Sendable {
    private let lock = NSLock()
    private let protectedDBURL: URL
    private var approvedToolKindsByWorktree: [String: Set<ACPToolKind>] = [:]
    private var approvedHostsByWorktree: [String: Set<String>] = [:]
    private var deniedHostsByWorktree: [String: Set<String>] = [:]

    public init(appGroupContainer: AppGroupContainer = AppGroupContainer()) {
        let rawDB = appGroupContainer.layoutURLs().db
        self.protectedDBURL = Self.canonicalizePath(rawDB.path, relativeTo: nil) ?? rawDB.standardizedFileURL
    }

    public init(protectedDBURL: URL) {
        self.protectedDBURL = Self.canonicalizePath(protectedDBURL.path, relativeTo: nil) ?? protectedDBURL.standardizedFileURL
    }

    /// Evaluates whether `action` may run automatically, requires explicit user confirmation, or must be denied.
    public func evaluate(_ action: ACPActionDescriptor, worktreeRoot: String) -> ACPPolicyEvaluation {
        guard let canonicalWorktree = Self.canonicalizePath(worktreeRoot, relativeTo: nil) else {
            return ACPPolicyEvaluation(
                decision: .deny(reason: "Worktree root '\(worktreeRoot)' could not be canonicalized."),
                isDestructive: false,
                resolvedTargetPath: nil
            )
        }

        var resolvedTarget: URL?
        if let rawTarget = action.targetPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTarget.isEmpty
        {
            guard let candidate = Self.canonicalizePath(rawTarget, relativeTo: canonicalWorktree) else {
                return ACPPolicyEvaluation(
                    decision: .deny(reason: "Target path '\(rawTarget)' failed symlink resolution (loop or invalid path)."),
                    isDestructive: false,
                    resolvedTargetPath: nil
                )
            }
            resolvedTarget = candidate

            if isInsideProtectedDB(candidate) {
                return ACPPolicyEvaluation(
                    decision: .deny(reason: "Access to protected internal database directory (\(protectedDBURL.lastPathComponent)) is denied."),
                    isDestructive: false,
                    resolvedTargetPath: candidate.path
                )
            }

            if !isPath(candidate, insideDirectory: canonicalWorktree) {
                return ACPPolicyEvaluation(
                    decision: .deny(reason: "Target path '\(candidate.path)' is outside worktree '\(canonicalWorktree.path)'."),
                    isDestructive: false,
                    resolvedTargetPath: candidate.path
                )
            }

            if isSensitiveFilename(candidate.lastPathComponent) {
                return ACPPolicyEvaluation(
                    decision: .requireUserConfirmation(
                        reason: "Accessing sensitive file '\(candidate.lastPathComponent)' requires explicit confirmation."
                    ),
                    isDestructive: false,
                    resolvedTargetPath: candidate.path
                )
            }
        }

        if let cmd = action.commandLine, !cmd.isEmpty {
            let tokens = tokenizeCommand(cmd)
            if let deniedReason = checkCommandLinePathViolations(tokens: tokens, worktree: canonicalWorktree) {
                return ACPPolicyEvaluation(
                    decision: .deny(reason: deniedReason),
                    isDestructive: false,
                    resolvedTargetPath: resolvedTarget?.path
                )
            }
            if let sensitiveName = tokens.compactMap({ token -> String? in
                guard !token.contains("://") else { return nil }
                let name = URL(fileURLWithPath: token).lastPathComponent
                return isSensitiveFilename(name) ? name : nil
            }).first {
                return ACPPolicyEvaluation(
                    decision: .requireUserConfirmation(
                        reason: "Command references sensitive file '\(sensitiveName)'."
                    ),
                    isDestructive: false,
                    resolvedTargetPath: resolvedTarget?.path
                )
            }
        }

        switch action.toolKind {
        case .readFile, .searchFiles, .editFileHashline, .writeFile:
            return ACPPolicyEvaluation(
                decision: .autoApprove,
                isDestructive: false,
                resolvedTargetPath: resolvedTarget?.path
            )

        case .gitCommand:
            return evaluateGitCommand(action.commandLine ?? "", worktree: canonicalWorktree, resolvedTarget: resolvedTarget)

        case .bunCommand:
            return evaluateBunCommand(action.commandLine ?? "", worktree: canonicalWorktree, resolvedTarget: resolvedTarget)

        case .runShell:
            return evaluateShellCommand(action.commandLine ?? "", worktree: canonicalWorktree, resolvedTarget: resolvedTarget)

        case .webFetch:
            return evaluateWebFetch(
                host: Self.normalizeHost(action.host ?? "") ?? Self.extractHost(fromCommandLine: action.commandLine),
                worktree: canonicalWorktree,
                resolvedTarget: resolvedTarget
            )

        case .webSearch:
            let scopedHost = Self.normalizeHost(action.host ?? "")
            if let scopedHost {
                if isHostDenied(scopedHost, forWorktree: canonicalWorktree.path) {
                    return ACPPolicyEvaluation(
                        decision: .deny(reason: "Outbound web search '\(scopedHost)' is denied for this worktree."),
                        isDestructive: false,
                        resolvedTargetPath: resolvedTarget?.path
                    )
                }
                if isHostApproved(scopedHost, forWorktree: canonicalWorktree.path)
                    || isToolApproved(.webSearch, forWorktree: canonicalWorktree.path)
                {
                    return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
                }
            } else if isToolApproved(.webSearch, forWorktree: canonicalWorktree.path) {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            let queryDesc = scopedHost ?? action.commandLine ?? "web search"
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(reason: "Outbound web search '\(queryDesc)' requires confirmation."),
                isDestructive: false,
                resolvedTargetPath: resolvedTarget?.path
            )

        case .browserAction:
            if let host = action.host?.lowercased(), host != "127.0.0.1", host != "localhost" {
                if isToolApproved(action.toolKind, forWorktree: canonicalWorktree.path) {
                    return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
                }
                return ACPPolicyEvaluation(
                    decision: .requireUserConfirmation(reason: "Browser automation on '\(host)' requires confirmation."),
                    isDestructive: false,
                    resolvedTargetPath: resolvedTarget?.path
                )
            }
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)

        case .spawnSubAgent:
            if action.subAgentCount > 3 && !isToolApproved(.spawnSubAgent, forWorktree: canonicalWorktree.path) {
                return ACPPolicyEvaluation(
                    decision: .requireUserConfirmation(
                        reason: "Spawning \(action.subAgentCount) sub-agents exceeds the auto-approve threshold (3)."
                    ),
                    isDestructive: false,
                    resolvedTargetPath: resolvedTarget?.path
                )
            }
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }
    }

    /// Persists `.approveForWorktree` decisions in the policy's per-worktree allowlist.
    public func recordApproval(
        for toolKind: ACPToolKind,
        response: ACPPermissionResponse,
        worktreeRoot: String
    ) {
        guard response == .approveForWorktree else { return }
        let canonical = Self.canonicalizePath(worktreeRoot, relativeTo: nil)?.path ?? worktreeRoot
        _ = lock.withLock {
            approvedToolKindsByWorktree[canonical, default: []].insert(toolKind)
        }
    }

    /// Persists `.approveForWorktree` decisions, scoping `.webFetch` / `.webSearch` to `host` when provided
    /// instead of approving all outbound domains for the worktree.
    public func recordApproval(
        for toolKind: ACPToolKind,
        response: ACPPermissionResponse,
        worktreeRoot: String,
        host: String?
    ) {
        guard response == .approveForWorktree else { return }
        if toolKind == .webFetch || toolKind == .webSearch {
            if let normalizedHost = host.flatMap(Self.normalizeHost) {
                approveHost(normalizedHost, forWorktree: worktreeRoot)
            }
            return
        }
        let canonical = Self.canonicalizePath(worktreeRoot, relativeTo: nil)?.path ?? worktreeRoot
        _ = lock.withLock {
            approvedToolKindsByWorktree[canonical, default: []].insert(toolKind)
        }
    }

    public func isToolApproved(_ toolKind: ACPToolKind, forWorktree worktreePath: String) -> Bool {
        let canonical = Self.canonicalizePath(worktreePath, relativeTo: nil)?.path ?? worktreePath
        return lock.withLock {
            approvedToolKindsByWorktree[canonical]?.contains(toolKind) ?? false
        }
    }

    // MARK: - Per-Domain Network Approvals

    /// Normalizes a domain/host string (trimmed, lowercased, brackets & trailing dots removed). Rejects empty values.
    public static func normalizeHost(_ rawHost: String) -> String? {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else { return nil }
        return host
    }

    public func approveHost(_ host: String, forWorktree worktreeRoot: String) {
        guard let normalized = Self.normalizeHost(host) else { return }
        let canonical = Self.canonicalizePath(worktreeRoot, relativeTo: nil)?.path ?? worktreeRoot
        lock.withLock {
            deniedHostsByWorktree[canonical]?.remove(normalized)
            approvedHostsByWorktree[canonical, default: []].insert(normalized)
        }
    }

    public func denyHost(_ host: String, forWorktree worktreeRoot: String) {
        guard let normalized = Self.normalizeHost(host) else { return }
        let canonical = Self.canonicalizePath(worktreeRoot, relativeTo: nil)?.path ?? worktreeRoot
        lock.withLock {
            approvedHostsByWorktree[canonical]?.remove(normalized)
            deniedHostsByWorktree[canonical, default: []].insert(normalized)
        }
    }

    public func clearNetworkApprovals(forWorktree worktreeRoot: String) {
        let canonical = Self.canonicalizePath(worktreeRoot, relativeTo: nil)?.path ?? worktreeRoot
        lock.withLock {
            approvedHostsByWorktree.removeValue(forKey: canonical)
            deniedHostsByWorktree.removeValue(forKey: canonical)
            approvedToolKindsByWorktree[canonical]?.remove(.webFetch)
            approvedToolKindsByWorktree[canonical]?.remove(.webSearch)
        }
    }

    public func approvedHosts(forWorktree worktreeRoot: String) -> [String] {
        let canonical = Self.canonicalizePath(worktreeRoot, relativeTo: nil)?.path ?? worktreeRoot
        return lock.withLock {
            Array(approvedHostsByWorktree[canonical] ?? []).sorted()
        }
    }

    public func deniedHosts(forWorktree worktreeRoot: String) -> [String] {
        let canonical = Self.canonicalizePath(worktreeRoot, relativeTo: nil)?.path ?? worktreeRoot
        return lock.withLock {
            Array(deniedHostsByWorktree[canonical] ?? []).sorted()
        }
    }

    public func isHostApproved(_ host: String, forWorktree worktreeRoot: String) -> Bool {
        guard let normalized = Self.normalizeHost(host) else { return false }
        let canonical = Self.canonicalizePath(worktreeRoot, relativeTo: nil)?.path ?? worktreeRoot
        return lock.withLock {
            approvedHostsByWorktree[canonical]?.contains(normalized) ?? false
        }
    }

    public func isHostDenied(_ host: String, forWorktree worktreeRoot: String) -> Bool {
        guard let normalized = Self.normalizeHost(host) else { return false }
        let canonical = Self.canonicalizePath(worktreeRoot, relativeTo: nil)?.path ?? worktreeRoot
        return lock.withLock {
            deniedHostsByWorktree[canonical]?.contains(normalized) ?? false
        }
    }

    public func resetApprovals(forWorktree worktreeRoot: String? = nil) {
        lock.withLock {
            if let worktreeRoot {
                let canonical = Self.canonicalizePath(worktreeRoot, relativeTo: nil)?.path ?? worktreeRoot
                approvedToolKindsByWorktree.removeValue(forKey: canonical)
                approvedHostsByWorktree.removeValue(forKey: canonical)
                deniedHostsByWorktree.removeValue(forKey: canonical)
            } else {
                approvedToolKindsByWorktree.removeAll()
                approvedHostsByWorktree.removeAll()
                deniedHostsByWorktree.removeAll()
            }
        }
    }

    // MARK: - Command Evaluators

    private func evaluateGitCommand(
        _ commandLine: String,
        worktree: URL,
        resolvedTarget: URL?
    ) -> ACPPolicyEvaluation {
        let tokens = tokenizeCommand(commandLine)
        let subcommand = firstNonFlagGitToken(in: tokens)

        if subcommand == "push" {
            let isForce = tokens.contains { token in
                token == "--force" ||
                    token == "--force-with-lease" ||
                    token == "--force-if-includes" ||
                    token.hasPrefix("--force=") ||
                    (token.hasPrefix("-") && !token.hasPrefix("--") && token.dropFirst().contains("f")) ||
                    (!token.hasPrefix("-") && token.hasPrefix("+"))
            }
            if isForce {
                return ACPPolicyEvaluation(
                    decision: .requireUserConfirmation(reason: "Destructive `git push` force-update requires explicit confirmation."),
                    isDestructive: true,
                    resolvedTargetPath: resolvedTarget?.path
                )
            }
            if isToolApproved(.gitCommand, forWorktree: worktree.path) {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(reason: "`git push` modifies a remote repository and requires confirmation."),
                isDestructive: false,
                resolvedTargetPath: resolvedTarget?.path
            )
        }

        if subcommand == "reset", tokens.contains("--hard") {
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(reason: "`git reset --hard` discards uncommitted changes."),
                isDestructive: true,
                resolvedTargetPath: resolvedTarget?.path
            )
        }

        if subcommand == "clean", tokens.contains(where: { $0.hasPrefix("-") && !($0.hasPrefix("--")) && $0.dropFirst().contains("f") }) {
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(reason: "`git clean -f` permanently deletes untracked files."),
                isDestructive: true,
                resolvedTargetPath: resolvedTarget?.path
            )
        }

        let safeLocalSubcommands: Set<String> = [
            "status", "diff", "log", "add", "commit", "branch", "show", "rev-parse", "worktree", "switch", "checkout", "init",
        ]
        if let subcommand, safeLocalSubcommands.contains(subcommand) {
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }

        if isToolApproved(.gitCommand, forWorktree: worktree.path) {
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }
        return ACPPolicyEvaluation(
            decision: .requireUserConfirmation(reason: "Git command '\(commandLine)' requires confirmation."),
            isDestructive: false,
            resolvedTargetPath: resolvedTarget?.path
        )
    }

    private func evaluateBunCommand(
        _ commandLine: String,
        worktree: URL,
        resolvedTarget: URL?
    ) -> ACPPolicyEvaluation {
        let tokens = tokenizeCommand(commandLine)
        let args = tokens.first?.lowercased() == "bun" ? Array(tokens.dropFirst()) : tokens
        let sub = args.first?.lowercased() ?? ""

        let autoApproved: Set<String> = ["install", "test", "run", "check", "--version", "-v", "x", "bunx"]
        if autoApproved.contains(sub) || isToolApproved(.bunCommand, forWorktree: worktree.path) {
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }

        return ACPPolicyEvaluation(
            decision: .requireUserConfirmation(reason: "Bun command '\(commandLine)' requires confirmation."),
            isDestructive: false,
            resolvedTargetPath: resolvedTarget?.path
        )
    }

    private func evaluateShellCommand(
        _ commandLine: String,
        worktree: URL,
        resolvedTarget: URL?
    ) -> ACPPolicyEvaluation {
        let trimmed = commandLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }

        let segments = splitShellSegments(trimmed)
        var strictestConfirmation: ACPPolicyEvaluation?

        for segment in segments {
            let eval = evaluateSingleShellSegment(segment, worktree: worktree, resolvedTarget: resolvedTarget)
            switch eval.decision {
            case .deny:
                return eval
            case .requireUserConfirmation:
                if strictestConfirmation == nil || (eval.isDestructive && strictestConfirmation?.isDestructive == false) {
                    strictestConfirmation = eval
                }
            case .autoApprove:
                continue
            }
        }

        // Command substitutions / subshells always require explicit confirmation even when
        // `.runShell` is approved for the worktree, because nested commands bypass segment checks.
        if trimmed.contains("$(") || trimmed.contains("`") {
            if let existing = strictestConfirmation, existing.isDestructive {
                return existing
            }
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(reason: "Shell command using subshells or command substitution requires confirmation."),
                isDestructive: false,
                resolvedTargetPath: resolvedTarget?.path
            )
        }

        // Simple I/O redirections require confirmation until `.runShell` is approved for the worktree
        // (destructive segment checks and redirection-target path checks above still win).
        if trimmed.contains(">>") || trimmed.contains(">") || trimmed.contains("<") {
            if let existing = strictestConfirmation, existing.isDestructive {
                return existing
            }
            if !isToolApproved(.runShell, forWorktree: worktree.path) {
                return ACPPolicyEvaluation(
                    decision: .requireUserConfirmation(reason: "Shell command using redirections requires confirmation."),
                    isDestructive: false,
                    resolvedTargetPath: resolvedTarget?.path
                )
            }
        }

        return strictestConfirmation ?? ACPPolicyEvaluation(
            decision: .autoApprove,
            isDestructive: false,
            resolvedTargetPath: resolvedTarget?.path
        )
    }

    private func evaluateSingleShellSegment(
        _ segment: String,
        worktree: URL,
        resolvedTarget: URL?
    ) -> ACPPolicyEvaluation {
        let tokens = tokenizeCommand(segment)
        guard let cmd = tokens.first?.lowercased(), !cmd.isEmpty else {
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }

        if cmd == "git" {
            return evaluateGitCommand(segment, worktree: worktree, resolvedTarget: resolvedTarget)
        }
        if cmd == "bun" || cmd == "bunx" {
            return evaluateBunCommand(segment, worktree: worktree, resolvedTarget: resolvedTarget)
        }
        if CurlCommandParser.isCurlBinary(cmd) {
            return evaluateCurlSegment(segment, worktree: worktree, resolvedTarget: resolvedTarget)
        }
        if cmd == "rm", tokens.contains(where: { $0.hasPrefix("-") && $0.contains("r") && $0.contains("f") }) {
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(reason: "Recursive forced deletion (`rm -rf`) requires confirmation."),
                isDestructive: true,
                resolvedTargetPath: resolvedTarget?.path
            )
        }

        let safeBuiltins: Set<String> = ["rg", "jq", "ls", "pwd", "cat", "echo", "mkdir", "touch", "head", "tail", "grep", "wc", "varbor"]
        if safeBuiltins.contains(cmd) || isToolApproved(.runShell, forWorktree: worktree.path) {
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }

        return ACPPolicyEvaluation(
            decision: .requireUserConfirmation(reason: "Shell command '\(segment)' requires confirmation."),
            isDestructive: false,
            resolvedTargetPath: resolvedTarget?.path
        )
    }

    // MARK: - Left-to-Right Prefix Symlink Resolution & Path Checks

    /// Resolves symlinks left-to-right across every existing prefix component (including broken symlinks)
    /// and folds `..` components accurately even across non-existent suffixes.
    public static func canonicalizePath(_ rawPath: String, relativeTo baseDirectory: URL?) -> URL? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else {
            return nil
        }

        var remaining: [String] = []
        var resolved: [String] = []

        if trimmed.hasPrefix("/") {
            remaining = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        } else if let baseDirectory {
            resolved = baseDirectory.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            remaining = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        } else {
            let cwd = FileManager.default.currentDirectoryPath
            resolved = cwd.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            remaining = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        }

        var symlinkHops = 0
        let maxSymlinkHops = 32
        var index = 0

        while index < remaining.count {
            let component = remaining[index]
            index += 1

            if component.isEmpty || component == "." {
                continue
            }
            if component == ".." {
                if !resolved.isEmpty {
                    resolved.removeLast()
                }
                continue
            }

            let candidatePath = "/" + (resolved + [component]).joined(separator: "/")
            var statBuf = stat()
            if lstat(candidatePath, &statBuf) == 0 && (statBuf.st_mode & S_IFMT) == S_IFLNK {
                symlinkHops += 1
                guard symlinkHops <= maxSymlinkHops else {
                    return nil
                }

                guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: candidatePath) else {
                    return nil
                }
                let destComponents = destination.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                if destination.hasPrefix("/") {
                    resolved.removeAll()
                }
                let tail = Array(remaining[index...])
                remaining = destComponents + tail
                index = 0
                continue
            }

            resolved.append(component)
        }

        let finalPath = "/" + resolved.joined(separator: "/")
        return URL(fileURLWithPath: finalPath).standardizedFileURL
    }

    private func isInsideProtectedDB(_ candidate: URL) -> Bool {
        if isPath(candidate, insideDirectory: protectedDBURL) {
            return true
        }
        let path = candidate.path
        return path.contains("/VibeArborInternal.noindex/db/") || path.hasSuffix("/VibeArborInternal.noindex/db")
    }

    private func isPath(_ candidate: URL, insideDirectory directory: URL) -> Bool {
        let dirPath = directory.path
        let candPath = candidate.path
        if candPath == dirPath {
            return true
        }
        let prefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        return candPath.hasPrefix(prefix)
    }

    private func isSensitiveFilename(_ filename: String) -> Bool {
        let lower = filename.lowercased()
        if lower == ".env" || lower.hasPrefix(".env.") {
            return true
        }
        if lower.hasSuffix(".pem") || lower.hasSuffix(".key") {
            return true
        }
        if lower.hasPrefix("id_ed25519") || lower.hasPrefix("id_rsa") {
            return true
        }
        return false
    }

    private func checkCommandLinePathViolations(tokens: [String], worktree: URL) -> String? {
        for rawToken in tokens {
            let redirParts = rawToken.split(whereSeparator: { $0 == ">" || $0 == "<" }).map(String.init)
            var candidates: [String] = []
            for part in redirParts where !part.isEmpty {
                if let eqIdx = part.firstIndex(of: "=") {
                    candidates.append(String(part[part.index(after: eqIdx)...]))
                } else {
                    candidates.append(part)
                }
            }

            for rawCandidate in candidates {
                let token = rawCandidate.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`()"))
                guard !token.isEmpty else { continue }
                if token.contains("://") || token == "/dev/null" { continue }
                if token.contains("VibeArborInternal.noindex/db") {
                    return "Command references protected database directory ('\(token)')."
                }

                let hasParentRef = token.split(separator: "/").contains("..")
                let isAbsolutePath = token.hasPrefix("/")
                guard isAbsolutePath || hasParentRef else { continue }

                guard let resolved = Self.canonicalizePath(token, relativeTo: worktree) else {
                    return "Command path '\(token)' could not be safely resolved."
                }
                if isInsideProtectedDB(resolved) {
                    return "Command path '\(resolved.path)' targets protected internal database."
                }
                if !isPath(resolved, insideDirectory: worktree) {
                    return "Command path '\(resolved.path)' escapes active worktree '\(worktree.path)'."
                }
            }
        }
        return nil
    }

    private func evaluateCurlSegment(
        _ segment: String,
        worktree: URL,
        resolvedTarget: URL?
    ) -> ACPPolicyEvaluation {
        let targets = CurlCommandParser.extractURLsAndHosts(fromSegment: segment)
        if targets.isEmpty {
            return evaluateWebFetch(host: nil, worktree: worktree, resolvedTarget: resolvedTarget)
        }

        var firstConfirmation: ACPPolicyEvaluation?
        for target in targets {
            let eval = evaluateWebFetch(host: target.host, worktree: worktree, resolvedTarget: resolvedTarget)
            switch eval.decision {
            case .deny:
                return eval
            case .requireUserConfirmation:
                if firstConfirmation == nil || (target.host != nil && firstConfirmation?.decision == .requireUserConfirmation(reason: "Outbound web fetch to 'external host' requires confirmation.")) {
                    firstConfirmation = eval
                }
            case .autoApprove:
                continue
            }
        }
        return firstConfirmation ?? ACPPolicyEvaluation(
            decision: .autoApprove,
            isDestructive: false,
            resolvedTargetPath: resolvedTarget?.path
        )
    }

    private func evaluateWebFetch(
        host: String?,
        worktree: URL,
        resolvedTarget: URL?
    ) -> ACPPolicyEvaluation {
        if let host {
            if isHostDenied(host, forWorktree: worktree.path) {
                return ACPPolicyEvaluation(
                    decision: .deny(reason: "Outbound web fetch to '\(host)' is denied for this worktree."),
                    isDestructive: false,
                    resolvedTargetPath: resolvedTarget?.path
                )
            }
            if isHostApproved(host, forWorktree: worktree.path) || isToolApproved(.webFetch, forWorktree: worktree.path) {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(reason: "Outbound web fetch to '\(host)' requires confirmation."),
                isDestructive: false,
                resolvedTargetPath: resolvedTarget?.path
            )
        }

        if isToolApproved(.webFetch, forWorktree: worktree.path) {
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }
        return ACPPolicyEvaluation(
            decision: .requireUserConfirmation(reason: "Outbound web fetch to 'external host' requires confirmation."),
            isDestructive: false,
            resolvedTargetPath: resolvedTarget?.path
        )
    }

    /// Extracts a normalized target host from a URL string or shell/curl command line using `CurlCommandParser`.
    public static func extractHost(fromCommandLine commandLine: String?) -> String? {
        guard let raw = commandLine?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.contains("://"),
           !raw.contains(where: \.isWhitespace),
           let host = URL(string: raw)?.host,
           let normalized = normalizeHost(host)
        {
            return normalized
        }

        let curlTargets = CurlCommandParser.extractAllCurlTargets(fromCommandLine: raw)
        if !curlTargets.isEmpty {
            return curlTargets.compactMap(\.host).first
        }

        let tokens = CurlCommandParser.shellSplitTokens(raw)
        if tokens.count == 1, !tokens[0].hasPrefix("-"), !tokens[0].contains("/") {
            return normalizeHost(tokens[0])
        }
        for token in tokens where token.contains("://") {
            if let host = URL(string: token)?.host, let normalized = normalizeHost(host) {
                return normalized
            }
        }
        return nil
    }

    /// Returns all target `(url, host)` pairs across any `curl` segments in `commandLine`.
    public static func extractCurlTargets(from commandLine: String?) -> [CurlCommandParser.ExtractedTarget] {
        CurlCommandParser.extractAllCurlTargets(fromCommandLine: commandLine)
    }

    /// Returns the target host if `commandLine` is a shell command whose only network/non-builtin action is `curl` to a single host.
    public static func extractCurlHost(from commandLine: String?) -> String? {
        guard let raw = commandLine?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let segments = CurlCommandParser.splitShellSegments(raw)
        var foundHost: String?
        let safeBuiltins: Set<String> = ["rg", "jq", "ls", "pwd", "cat", "echo", "mkdir", "touch", "head", "tail", "grep", "wc", "varbor"]
        for segment in segments {
            let tokens = CurlCommandParser.shellSplitTokens(segment)
            guard let cmd = tokens.first?.lowercased(), !cmd.isEmpty else { continue }
            if CurlCommandParser.isCurlBinary(cmd) {
                let targets = CurlCommandParser.extractURLsAndHosts(fromSegment: segment)
                guard !targets.isEmpty else { return nil }
                for target in targets {
                    guard let host = target.host else { return nil }
                    if let existing = foundHost, existing != host {
                        return nil
                    }
                    foundHost = host
                }
            } else if !safeBuiltins.contains(cmd) {
                return nil
            }
        }
        return foundHost
    }

    private func splitShellSegments(_ commandLine: String) -> [String] {
        CurlCommandParser.splitShellSegments(commandLine)
    }

    private func tokenizeCommand(_ commandLine: String) -> [String] {
        commandLine
            .split(whereSeparator: \.isWhitespace)
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
    }

    private func firstNonFlagGitToken(in tokens: [String]) -> String? {
        var index = 0
        if tokens.first?.lowercased() == "git" {
            index = 1
        }
        while index < tokens.count {
            let token = tokens[index]
            if token == "-C" || token == "-c" || token == "--git-dir" || token == "--work-tree" {
                index += 2
                continue
            }
            if token.hasPrefix("-") {
                index += 1
                continue
            }
            return token.lowercased()
        }
        return nil
    }
}
