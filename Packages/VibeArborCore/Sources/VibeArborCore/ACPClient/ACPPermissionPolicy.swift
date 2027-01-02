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
    private var configuredApprovalMode: OmpApprovalMode = .defaultMode
    private var activeSessionApprovalModeOverride: OmpApprovalMode?
    private var approvedToolKindsByWorktree: [String: Set<ACPToolKind>] = [:]
    private var approvedFilePathsByWorktree: [String: [ACPToolKind: Set<String>]] = [:]
    private var approvedDirectoriesByWorktree: [String: [ACPToolKind: Set<String>]] = [:]
    private var approvedHostsByWorktree: [String: Set<String>] = [:]
    private var deniedHostsByWorktree: [String: Set<String>] = [:]
    private var userApprovalRules: [OmpApprovalRule] = []

    private static let cachedFileToolKinds: Set<ACPToolKind> = [.readFile, .searchFiles, .writeFile, .editFileHashline]
    private static let cachedReadToolKinds: [ACPToolKind] = [.readFile, .searchFiles]
    private static let cachedWriteAndReadToolKinds: [ACPToolKind] = [.writeFile, .editFileHashline, .readFile, .searchFiles]
    private static let safeReadOnlyBuiltins: Set<String> = [
        "rg", "jq", "ls", "pwd", "cat", "echo", "mkdir", "touch",
        "head", "tail", "less", "more", "grep", "wc", "varbor",
    ]

    public init(appGroupContainer: AppGroupContainer = AppGroupContainer()) {
        let rawDB = appGroupContainer.layoutURLs().db
        self.protectedDBURL = Self.canonicalizePath(rawDB.path, relativeTo: nil) ?? rawDB.standardizedFileURL
    }

    public init(protectedDBURL: URL) {
        self.protectedDBURL = Self.canonicalizePath(protectedDBURL.path, relativeTo: nil) ?? protectedDBURL.standardizedFileURL
    }

    /// Sets the persistent default approval mode configured in OMP settings (`tools.approvalMode`).
    public func setApprovalMode(_ mode: OmpApprovalMode) {
        lock.withLock {
            configuredApprovalMode = mode
        }
    }

    /// Returns the persistent configured approval mode (`tools.approvalMode`).
    public func approvalMode() -> OmpApprovalMode {
        lock.withLock {
            configuredApprovalMode
        }
    }

    /// Sets or clears the temporary per-session CLI launch approval mode override (`--yolo` / `--approval-mode`).
    public func setSessionApprovalModeOverride(_ mode: OmpApprovalMode?) {
        lock.withLock {
            activeSessionApprovalModeOverride = mode
        }
    }

    /// Returns the active session approval mode override, if any.
    public func sessionApprovalModeOverride() -> OmpApprovalMode? {
        lock.withLock {
            activeSessionApprovalModeOverride
        }
    }

    /// Returns the effective approval mode (`sessionApprovalModeOverride ?? configuredApprovalMode`).
    public func effectiveApprovalMode() -> OmpApprovalMode {
        lock.withLock {
            activeSessionApprovalModeOverride ?? configuredApprovalMode
        }
    }

    /// Checks only inviolable path boundaries (canonicalization, protected DB, worktree confinement,
    /// and sensitive filenames) without consulting `effectiveApprovalMode()` or custom rules.
    public func isSensitiveOrBlockedPath(_ rawTarget: String, worktreeRoot: String) -> Bool {
        guard let canonicalWorktree = Self.canonicalizePath(worktreeRoot, relativeTo: nil) else {
            return true
        }
        let trimmedTarget = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTarget.isEmpty else {
            return false
        }
        guard let candidate = Self.canonicalizePath(trimmedTarget, relativeTo: canonicalWorktree) else {
            return true
        }
        if isInsideProtectedDB(candidate) {
            return true
        }
        if !isPath(candidate, insideDirectory: canonicalWorktree) {
            return true
        }
        return isSensitiveFilename(candidate.lastPathComponent)
    }

    /// Replaces the active custom approval rules (`OmpApprovalRule`) evaluated after inviolable security guards.
    public func setCustomRules(_ rules: [OmpApprovalRule]) {
        lock.withLock {
            userApprovalRules = rules
        }
    }

    /// Returns a snapshot of the currently configured custom approval rules.
    public func customRules() -> [OmpApprovalRule] {
        lock.withLock {
            userApprovalRules
        }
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

        var sensitiveFileReason: String?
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
                sensitiveFileReason = "Accessing sensitive file '\(candidate.lastPathComponent)' requires explicit confirmation."
            }

            if action.toolKind == .writeFile || action.toolKind == .editFileHashline {
                if isProtectedGitHooksPath(candidate, worktree: canonicalWorktree) {
                    return ACPPolicyEvaluation(
                        decision: .deny(reason: "Writing to .git/hooks ('\(candidate.path)') is strictly prohibited."),
                        isDestructive: false,
                        resolvedTargetPath: candidate.path
                    )
                }
                if isInsideGitMetadataDir(candidate, worktree: canonicalWorktree) {
                    return ACPPolicyEvaluation(
                        decision: .deny(reason: "Writing to .git metadata ('\(candidate.path)') is strictly prohibited."),
                        isDestructive: false,
                        resolvedTargetPath: candidate.path
                    )
                }
            }
        }

        if let cmd = action.commandLine, !cmd.isEmpty {
            let cmdSecurity = evaluateCommandLineSecurity(commandLine: cmd, worktree: canonicalWorktree, depth: 0)
            if let deniedReason = cmdSecurity.deniedReason {
                return ACPPolicyEvaluation(
                    decision: .deny(reason: deniedReason),
                    isDestructive: false,
                    resolvedTargetPath: resolvedTarget?.path
                )
            }
            if sensitiveFileReason == nil {
                sensitiveFileReason = cmdSecurity.sensitiveFileReason
            }
        }

        let activeRules = enabledCustomRules()

        // Precedence: custom `.deny` wins even over sensitive-file prompt (stricter).
        if let denyEval = evaluateCustomDenyRules(action, rules: activeRules, resolvedTarget: resolvedTarget) {
            return denyEval
        }

        // Inviolable sensitive-file guard: NEVER bypassed by `.yolo` or any `.allow` custom rule.
        if let sensitiveFileReason {
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(reason: sensitiveFileReason),
                isDestructive: false,
                resolvedTargetPath: resolvedTarget?.path
            )
        }

        // Precedence: `.ask` wins over `.yolo`, `.write`, `.allow`, and session approvals.
        if let askEval = evaluateCustomAskRules(action, rules: activeRules, resolvedTarget: resolvedTarget) {
            return askEval
        }

        let mode = effectiveApprovalMode()

        switch action.toolKind {
        case .readFile, .searchFiles, .editFileHashline, .writeFile:
            switch mode {
            case .yolo, .write:
                return ACPPolicyEvaluation(
                    decision: .autoApprove,
                    isDestructive: false,
                    resolvedTargetPath: resolvedTarget?.path
                )
            case .alwaysAsk:
                if action.toolKind == .readFile || action.toolKind == .searchFiles {
                    return ACPPolicyEvaluation(
                        decision: .autoApprove,
                        isDestructive: false,
                        resolvedTargetPath: resolvedTarget?.path
                    )
                }
                if isToolApproved(action.toolKind, forWorktree: canonicalWorktree.path)
                    || matchesCustomToolRule(toolKind: action.toolKind, action: .allow, rules: activeRules) != nil
                {
                    return ACPPolicyEvaluation(
                        decision: .autoApprove,
                        isDestructive: false,
                        resolvedTargetPath: resolvedTarget?.path
                    )
                }
                let targetDesc = resolvedTarget?.lastPathComponent ?? action.targetPath ?? "workspace file"
                return ACPPolicyEvaluation(
                    decision: .requireUserConfirmation(
                        reason: "Modifying '\(targetDesc)' (\(action.toolKind.rawValue)) requires confirmation in Always ask mode."
                    ),
                    isDestructive: false,
                    resolvedTargetPath: resolvedTarget?.path
                )
            case .alwaysAskCached:
                let targetApproved = resolvedTarget.map {
                    isPathApproved($0, toolKind: action.toolKind, forWorktree: canonicalWorktree.path)
                } ?? false
                if isToolApproved(action.toolKind, forWorktree: canonicalWorktree.path)
                    || targetApproved
                    || matchesCustomToolRule(toolKind: action.toolKind, action: .allow, rules: activeRules) != nil
                {
                    return ACPPolicyEvaluation(
                        decision: .autoApprove,
                        isDestructive: false,
                        resolvedTargetPath: resolvedTarget?.path
                    )
                }
                let targetDesc = resolvedTarget?.lastPathComponent ?? action.targetPath ?? "workspace file"
                return ACPPolicyEvaluation(
                    decision: .requireUserConfirmation(
                        reason: "Accessing '\(targetDesc)' (\(action.toolKind.rawValue)) requires confirmation in Ask and remember mode (Approve for Session remembers the file and its folder)."
                    ),
                    isDestructive: false,
                    resolvedTargetPath: resolvedTarget?.path
                )
            }

        case .gitCommand:
            return evaluateGitCommand(
                action.commandLine ?? "",
                worktree: canonicalWorktree,
                resolvedTarget: resolvedTarget,
                rules: activeRules,
                mode: mode
            )

        case .bunCommand:
            return evaluateBunCommand(
                action.commandLine ?? "",
                worktree: canonicalWorktree,
                resolvedTarget: resolvedTarget,
                rules: activeRules,
                mode: mode
            )

        case .runShell:
            return evaluateShellCommand(
                action.commandLine ?? "",
                worktree: canonicalWorktree,
                resolvedTarget: resolvedTarget,
                rules: activeRules,
                mode: mode
            )

        case .webFetch:
            return evaluateWebFetch(
                host: Self.normalizeHost(action.host ?? "") ?? Self.extractHost(fromCommandLine: action.commandLine),
                worktree: canonicalWorktree,
                resolvedTarget: resolvedTarget,
                rules: activeRules,
                mode: mode
            )

        case .webSearch:
            let scopedHost = Self.normalizeHost(action.host ?? "")
            if let scopedHost, isHostDenied(scopedHost, forWorktree: canonicalWorktree.path) {
                return ACPPolicyEvaluation(
                    decision: .deny(reason: "Outbound web search '\(scopedHost)' is denied for this worktree."),
                    isDestructive: false,
                    resolvedTargetPath: resolvedTarget?.path
                )
            }
            if mode == .yolo {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            if let scopedHost {
                if isHostApproved(scopedHost, forWorktree: canonicalWorktree.path)
                    || isToolApproved(.webSearch, forWorktree: canonicalWorktree.path)
                    || matchesCustomAllow(toolKind: .webSearch, host: scopedHost, rules: activeRules)
                {
                    return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
                }
            } else if isToolApproved(.webSearch, forWorktree: canonicalWorktree.path)
                || matchesCustomToolRule(toolKind: .webSearch, action: .allow, rules: activeRules) != nil
            {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            let queryDesc = scopedHost ?? action.commandLine ?? "web search"
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(reason: "Outbound web search '\(queryDesc)' requires confirmation."),
                isDestructive: false,
                resolvedTargetPath: resolvedTarget?.path
            )

        case .browserAction:
            if mode == .yolo {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            let rawHost = action.host?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedHost = rawHost.flatMap(Self.normalizeHost)
            let isLocalhost = (normalizedHost == nil || normalizedHost == "127.0.0.1" || normalizedHost == "localhost")
            if mode == .write && isLocalhost {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            if isToolApproved(action.toolKind, forWorktree: canonicalWorktree.path)
                || matchesCustomAllow(toolKind: .browserAction, host: normalizedHost, rules: activeRules)
            {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            let hostLabel = rawHost.flatMap { $0.isEmpty ? nil : $0 } ?? "localhost"
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(reason: "Browser automation on '\(hostLabel)' requires confirmation."),
                isDestructive: false,
                resolvedTargetPath: resolvedTarget?.path
            )

        case .spawnSubAgent:
            if mode == .yolo {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            if isToolApproved(.spawnSubAgent, forWorktree: canonicalWorktree.path)
                || matchesCustomToolRule(toolKind: .spawnSubAgent, action: .allow, rules: activeRules) != nil
            {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            if mode == .write {
                if action.subAgentCount > 3 {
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
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(
                    reason: "Spawning \(max(1, action.subAgentCount)) sub-agent(s) requires confirmation in \(mode.displayName) mode."
                ),
                isDestructive: false,
                resolvedTargetPath: resolvedTarget?.path
            )
        }
    }

    /// Persists `.approveForWorktree` decisions in the policy's per-worktree allowlist.
    public func recordApproval(
        for toolKind: ACPToolKind,
        response: ACPPermissionResponse,
        worktreeRoot: String
    ) {
        recordApproval(for: toolKind, response: response, worktreeRoot: worktreeRoot, targetPath: nil)
    }

    /// Persists `.approveForWorktree` decisions, caching file + parent folder grants in
    /// `always-ask-cached` mode when `targetPath` resolves inside `worktreeRoot`.
    public func recordApproval(
        for toolKind: ACPToolKind,
        response: ACPPermissionResponse,
        worktreeRoot: String,
        targetPath: String?
    ) {
        guard response == .approveForWorktree else { return }
        let canonicalWorktree = Self.canonicalizePath(worktreeRoot, relativeTo: nil)
        let canonicalKey = canonicalWorktree?.path ?? worktreeRoot

        lock.withLock {
            let mode = activeSessionApprovalModeOverride ?? configuredApprovalMode
            if mode == .alwaysAskCached,
               Self.cachedFileToolKinds.contains(toolKind),
               let canonicalWorktree,
               let rawTarget = targetPath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawTarget.isEmpty,
               let resolvedTarget = Self.canonicalizePath(rawTarget, relativeTo: canonicalWorktree),
               isPath(resolvedTarget, insideDirectory: canonicalWorktree)
            {
                let grantedKinds = (toolKind == .writeFile || toolKind == .editFileHashline)
                    ? Self.cachedWriteAndReadToolKinds
                    : Self.cachedReadToolKinds

                var isDir: ObjCBool = false
                let targetIsExistingDir = FileManager.default.fileExists(atPath: resolvedTarget.path, isDirectory: &isDir) && isDir.boolValue
                let rawParent = resolvedTarget.deletingLastPathComponent()
                let parentDir = Self.canonicalizePath(rawParent.path, relativeTo: nil) ?? rawParent.standardizedFileURL
                let parentInsideWorktree = isPath(parentDir, insideDirectory: canonicalWorktree)

                var fileMap = approvedFilePathsByWorktree[canonicalKey] ?? [:]
                var dirMap = approvedDirectoriesByWorktree[canonicalKey] ?? [:]
                for kind in grantedKinds {
                    fileMap[kind, default: []].insert(resolvedTarget.path)
                    if targetIsExistingDir {
                        dirMap[kind, default: []].insert(resolvedTarget.path)
                    }
                    if parentInsideWorktree {
                        dirMap[kind, default: []].insert(parentDir.path)
                    }
                }
                approvedFilePathsByWorktree[canonicalKey] = fileMap
                approvedDirectoriesByWorktree[canonicalKey] = dirMap
                return
            }

            approvedToolKindsByWorktree[canonicalKey, default: []].insert(toolKind)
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

    private func isPathApproved(_ resolvedTarget: URL, toolKind: ACPToolKind, forWorktree worktreePath: String) -> Bool {
        let canonicalWorktree = Self.canonicalizePath(worktreePath, relativeTo: nil)?.path ?? worktreePath
        let canonicalTarget = Self.canonicalizePath(resolvedTarget.path, relativeTo: nil) ?? resolvedTarget.standardizedFileURL
        let rawParent = canonicalTarget.deletingLastPathComponent()
        let targetParentPath = (Self.canonicalizePath(rawParent.path, relativeTo: nil) ?? rawParent.standardizedFileURL).path
        return lock.withLock {
            if approvedFilePathsByWorktree[canonicalWorktree]?[toolKind]?.contains(canonicalTarget.path) == true {
                return true
            }
            if let dirs = approvedDirectoriesByWorktree[canonicalWorktree]?[toolKind] {
                return dirs.contains(targetParentPath)
            }
            return false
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
                approvedFilePathsByWorktree.removeValue(forKey: canonical)
                approvedDirectoriesByWorktree.removeValue(forKey: canonical)
                approvedHostsByWorktree.removeValue(forKey: canonical)
                deniedHostsByWorktree.removeValue(forKey: canonical)
            } else {
                approvedToolKindsByWorktree.removeAll()
                approvedFilePathsByWorktree.removeAll()
                approvedDirectoriesByWorktree.removeAll()
                approvedHostsByWorktree.removeAll()
                deniedHostsByWorktree.removeAll()
            }
        }
    }

    // MARK: - Command Evaluators

    private func evaluateGitCommand(
        _ commandLine: String,
        worktree: URL,
        resolvedTarget: URL?,
        rules: [OmpApprovalRule],
        mode: OmpApprovalMode
    ) -> ACPPolicyEvaluation {
        let trimmed = commandLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = tokenizeCommand(trimmed)
        if let deniedReason = Self.checkDangerousGitConfigViolation(in: tokens) {
            return ACPPolicyEvaluation(
                decision: .deny(reason: deniedReason),
                isDestructive: false,
                resolvedTargetPath: resolvedTarget?.path
            )
        }

        if mode == .yolo {
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }

        let subcommand = Self.firstNonFlagGitToken(in: tokens)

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
            if isToolApproved(.gitCommand, forWorktree: worktree.path)
                || matchesCustomCommandAllow(segment: trimmed, toolKind: .gitCommand, rules: rules)
            {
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

        let isCleanForce = tokens.contains { token in
            let lower = token.lowercased()
            if lower == "--force" || lower.hasPrefix("--force=") {
                return true
            }
            return token.hasPrefix("-") && !token.hasPrefix("--") && token.dropFirst().contains("f")
        }
        if subcommand == "clean", isCleanForce {
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(reason: "`git clean -f` permanently deletes untracked files."),
                isDestructive: true,
                resolvedTargetPath: resolvedTarget?.path
            )
        }

        let safeLocalSubcommands: Set<String> = [
            "status", "diff", "log", "add", "commit", "branch", "show", "rev-parse", "worktree", "switch", "checkout", "init",
            "rev-list", "merge-base", "cat-file", "ls-files", "ls-tree", "diff-tree",
        ]
        if mode == .write, let subcommand, safeLocalSubcommands.contains(subcommand) {
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }

        if isToolApproved(.gitCommand, forWorktree: worktree.path)
            || matchesCustomCommandAllow(segment: trimmed, toolKind: .gitCommand, rules: rules)
        {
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
        resolvedTarget: URL?,
        rules: [OmpApprovalRule],
        mode: OmpApprovalMode
    ) -> ACPPolicyEvaluation {
        if mode == .yolo {
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }

        let trimmed = commandLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = tokenizeCommand(trimmed)
        let args = tokens.first?.lowercased() == "bun" ? Array(tokens.dropFirst()) : tokens
        let sub = args.first?.lowercased() ?? ""

        let autoApproved: Set<String> = ["install", "test", "run", "check", "--version", "-v", "x", "bunx"]
        if (mode == .write && autoApproved.contains(sub))
            || isToolApproved(.bunCommand, forWorktree: worktree.path)
            || matchesCustomCommandAllow(segment: trimmed, toolKind: .bunCommand, rules: rules)
        {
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
        resolvedTarget: URL?,
        rules: [OmpApprovalRule],
        mode: OmpApprovalMode
    ) -> ACPPolicyEvaluation {
        let trimmed = commandLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }

        // Enforce denied worktree hosts even inside subshells (`$(curl ...)`) or quoted tokens.
        if let deniedHost = findDeniedHostInCommandLine(trimmed, worktreePath: worktree.path, depth: 0) {
            return ACPPolicyEvaluation(
                decision: .deny(reason: "Outbound web fetch to '\(deniedHost)' is denied for this worktree."),
                isDestructive: false,
                resolvedTargetPath: resolvedTarget?.path
            )
        }

        let scannedSegments = ShellCommandScanner.scanCommandLineWithRawSegments(trimmed)
        var strictestConfirmation: ACPPolicyEvaluation?

        for entry in scannedSegments {
            let eval = evaluateSingleShellSegment(
                entry.raw,
                scannedSegment: entry.segment,
                worktree: worktree,
                resolvedTarget: resolvedTarget,
                rules: rules,
                mode: mode
            )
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

        // Command substitutions / subshells (and fail-closed parse failures) require confirmation in non-yolo modes,
        // because nested commands bypass segment checks. In `.yolo` mode (after segment denials above), auto-approve.
        if scannedSegments.contains(where: { $0.segment.hasUnquotedCommandSubst || $0.segment.parseFailed }) {
            if mode == .yolo {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            if let existing = strictestConfirmation, existing.isDestructive {
                return existing
            }
            let hasSubst = scannedSegments.contains { $0.segment.hasUnquotedCommandSubst }
            let reason = hasSubst
                ? "Shell command using subshells or command substitution requires confirmation."
                : "Shell command could not be safely parsed and requires confirmation."
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(reason: reason),
                isDestructive: false,
                resolvedTargetPath: resolvedTarget?.path
            )
        }

        // Simple I/O redirections (and fail-closed parse failures) require confirmation in non-yolo modes until `.runShell`
        // is approved for the worktree or allowed via a custom `.runShell` Allow rule (destructive segment checks still win).
        if scannedSegments.contains(where: { $0.segment.hasUnquotedRedirection || $0.segment.parseFailed }) {
            if mode == .yolo {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            if let existing = strictestConfirmation, existing.isDestructive {
                return existing
            }
            let shellAllowed = isToolApproved(.runShell, forWorktree: worktree.path)
                || matchesCustomToolRule(toolKind: .runShell, action: .allow, rules: rules) != nil
            if !shellAllowed {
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
        scannedSegment: ScannedShellSegment,
        worktree: URL,
        resolvedTarget: URL?,
        rules: [OmpApprovalRule],
        mode: OmpApprovalMode
    ) -> ACPPolicyEvaluation {
        let trimmedSegment = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = ShellCommandScanner.unwrappedCommandWords(in: scannedSegment)
        guard let rawCmd = tokens.first, !rawCmd.isEmpty else {
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }
        let cmd = rawCmd.lowercased()
        let baseCmd = URL(fileURLWithPath: cmd).lastPathComponent.lowercased()

        if baseCmd == "git" {
            return evaluateGitCommand(trimmedSegment, worktree: worktree, resolvedTarget: resolvedTarget, rules: rules, mode: mode)
        }
        if baseCmd == "bun" || baseCmd == "bunx" {
            return evaluateBunCommand(trimmedSegment, worktree: worktree, resolvedTarget: resolvedTarget, rules: rules, mode: mode)
        }
        if CurlCommandParser.isCurlBinary(cmd) {
            return evaluateCurlSegment(
                Self.shellJoinForCurlParser(tokens),
                worktree: worktree,
                resolvedTarget: resolvedTarget,
                rules: rules,
                mode: mode
            )
        }
        if baseCmd == "rm", tokens.contains(where: { $0.hasPrefix("-") && $0.contains("r") && $0.contains("f") }) {
            if mode == .yolo {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(reason: "Recursive forced deletion (`rm -rf`) requires confirmation."),
                isDestructive: true,
                resolvedTargetPath: resolvedTarget?.path
            )
        }
        if baseCmd == "find", tokens.dropFirst().contains("-delete") {
            if mode == .yolo {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(reason: "Deleting files via `find -delete` requires confirmation."),
                isDestructive: true,
                resolvedTargetPath: resolvedTarget?.path
            )
        }

        if InternalCLIRouter.handlesCommand(baseCmd),
           tokens.count >= 3,
           tokens[1].lowercased() == "workspaces",
           (tokens[2].lowercased() == "delete" || tokens[2].lowercased() == "remove"),
           !tokens.dropFirst(3).prefix(while: { $0 != "--" }).contains(where: { $0 == "--help" || $0 == "-h" })
        {
            if mode == .yolo {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(
                    reason: "Deleting a workspace worktree via `\(baseCmd) workspaces delete` requires confirmation."
                ),
                isDestructive: true,
                resolvedTargetPath: resolvedTarget?.path
            )
        }

        if mode == .yolo {
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }

        if (mode == .write && Self.safeReadOnlyBuiltins.contains(cmd))
            || isToolApproved(.runShell, forWorktree: worktree.path)
            || matchesCustomCommandAllow(segment: trimmedSegment, toolKind: .runShell, rules: rules)
        {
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

    private func isPathCaseInsensitive(_ candidate: URL, insideDirectory directory: URL) -> Bool {
        let dirComps = directory.pathComponents.map { $0.lowercased() }
        let candComps = candidate.pathComponents.map { $0.lowercased() }
        guard candComps.count >= dirComps.count else { return false }
        return Array(candComps.prefix(dirComps.count)) == dirComps
    }

    private func isProtectedGitHooksPath(_ candidate: URL, worktree: URL) -> Bool {
        let worktreeHooks = worktree
            .appendingPathComponent(".git", isDirectory: true)
            .appendingPathComponent("hooks", isDirectory: true)
            .standardizedFileURL
        if isPathCaseInsensitive(candidate, insideDirectory: worktreeHooks) {
            return true
        }
        let comps = candidate.pathComponents
        for idx in 0..<max(0, comps.count - 1) {
            if comps[idx].lowercased() == ".git" && comps[idx + 1].lowercased() == "hooks" {
                return true
            }
        }
        return false
    }

    private func isInsideGitMetadataDir(_ candidate: URL, worktree: URL) -> Bool {
        let worktreeGit = worktree
            .appendingPathComponent(".git", isDirectory: true)
            .standardizedFileURL
        if isPathCaseInsensitive(candidate, insideDirectory: worktreeGit) {
            return true
        }
        if isPathCaseInsensitive(candidate, insideDirectory: worktree) {
            let relComps = candidate.pathComponents.dropFirst(worktree.pathComponents.count)
            if relComps.contains(where: { $0.lowercased() == ".git" }) {
                return true
            }
        }
        return false
    }

    private func directoryContainsGitHooks(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink
        {
            return false
        }
        var stack: [URL] = [url]
        while let dir = stack.popLast() {
            let dirIsGit = dir.lastPathComponent.lowercased() == ".git"
            guard let children = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            ) else {
                continue
            }
            for child in children {
                let nameLower = child.lastPathComponent.lowercased()
                if dirIsGit && nameLower == "hooks" {
                    return true
                }
                let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true {
                    continue
                }
                if values?.isDirectory == true {
                    stack.append(child)
                }
            }
        }
        return false
    }

    private func directoryContainsGitMetadata(_ url: URL) -> Bool {
        if url.lastPathComponent.lowercased() == ".git" {
            return FileManager.default.fileExists(atPath: url.path)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink
        {
            return false
        }
        var stack: [URL] = [url]
        while let dir = stack.popLast() {
            guard let children = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            ) else {
                continue
            }
            for child in children {
                if child.lastPathComponent.lowercased() == ".git" {
                    return true
                }
                let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true {
                    continue
                }
                if values?.isDirectory == true {
                    stack.append(child)
                }
            }
        }
        return false
    }

    private struct MutatingWriteAnalysis {
        var writeTargets: [String] = []
        var gitDirTargetCandidates: [String] = []
        var dirDeleteOrMoveCandidates: [String] = []
        var findDeleteUnsafeRoots: [String] = []
        var findDeleteHasGitOrHooksOperand = false
        var gitConfigFileTargets: [String] = []
    }

    private static func analyzeFallbackMutatingWrites(tokens: [String]) -> MutatingWriteAnalysis {
        var analysis = MutatingWriteAnalysis(writeTargets: tokens)
        let cleaned = tokens.map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`()"))
        }
        let cmdNames = cleaned.map {
            URL(fileURLWithPath: $0).lastPathComponent.lowercased()
        }

        if cmdNames.contains(where: { $0 == "rm" || $0 == "mv" || $0 == "rmdir" }) {
            analysis.gitDirTargetCandidates = tokens
            analysis.dirDeleteOrMoveCandidates = tokens
        } else if cmdNames.contains("cp") {
            analysis.gitDirTargetCandidates = tokens
        }

        if let findIdx = cmdNames.firstIndex(of: "find"),
           cleaned.contains("-delete")
        {
            var roots: [String] = []
            for tok in cleaned[(findIdx + 1)...] {
                if tok.isEmpty { continue }
                if tok.hasPrefix("-") || tok == "!" || tok == "(" {
                    break
                }
                roots.append(tok)
            }
            if roots.isEmpty {
                roots.append(".")
            }
            analysis.findDeleteUnsafeRoots = roots
            if cleaned.contains(where: {
                let lower = $0.lowercased()
                return lower.contains(".git") || lower.contains("hooks")
            }) {
                analysis.findDeleteHasGitOrHooksOperand = true
            }
        }

        return analysis
    }

    private func checkGitHooksWriteViolations(
        analysis: MutatingWriteAnalysis,
        worktree: URL
    ) -> String? {
        for rawToken in analysis.writeTargets {
            let token = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`()"))
            guard !token.isEmpty, token != "/dev/null" else { continue }
            guard let resolved = Self.canonicalizePath(token, relativeTo: worktree) else {
                return "Write target '\(token)' could not be safely resolved."
            }
            if isProtectedGitHooksPath(resolved, worktree: worktree) {
                return "Writing to .git/hooks ('\(resolved.path)') is strictly prohibited."
            }
            if isInsideGitMetadataDir(resolved, worktree: worktree) {
                return "Writing to or mutating .git metadata ('\(resolved.path)') outside git is strictly prohibited."
            }
        }

        for rawToken in analysis.gitConfigFileTargets {
            let token = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`()"))
            guard !token.isEmpty else { continue }
            guard let resolved = Self.canonicalizePath(token, relativeTo: worktree) else {
                return "Git config file target '\(token)' could not be safely resolved."
            }
            if isProtectedGitHooksPath(resolved, worktree: worktree) {
                return "Writing to .git/hooks ('\(resolved.path)') is strictly prohibited."
            }
            if isInsideGitMetadataDir(resolved, worktree: worktree) {
                let comps = resolved.pathComponents
                let isStandardGitConfig = comps.count >= 2
                    && comps[comps.count - 2].lowercased() == ".git"
                    && comps[comps.count - 1].lowercased() == "config"
                if !isStandardGitConfig {
                    return "Writing to or accessing .git metadata ('\(resolved.path)') via `git config -f` is strictly prohibited."
                }
            }
        }

        for rawToken in analysis.gitDirTargetCandidates {
            let token = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`()"))
            guard !token.isEmpty, token != "/dev/null" else { continue }
            guard let resolved = Self.canonicalizePath(token, relativeTo: worktree) else {
                return "Target '\(token)' could not be safely resolved."
            }
            if resolved.lastPathComponent.lowercased() == ".git" {
                if directoryContainsGitHooks(resolved) {
                    return "Mutating .git directory ('\(resolved.path)') is prohibited to protect .git/hooks."
                }
                return "Writing to or mutating .git metadata ('\(resolved.path)') outside git is strictly prohibited."
            }
        }

        for rawToken in analysis.dirDeleteOrMoveCandidates {
            let token = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`()"))
            guard !token.isEmpty, token != "/dev/null" else { continue }
            guard let resolved = Self.canonicalizePath(token, relativeTo: worktree) else {
                return "Target '\(token)' could not be safely resolved."
            }
            if directoryContainsGitHooks(resolved) {
                return "Deleting or moving directory containing .git/hooks ('\(resolved.path)') is strictly prohibited."
            }
            if directoryContainsGitMetadata(resolved) {
                return "Deleting or moving directory containing .git metadata ('\(resolved.path)') outside git is strictly prohibited."
            }
        }

        if analysis.findDeleteHasGitOrHooksOperand {
            return "Running `find -delete` with .git/hooks operand is strictly prohibited."
        }

        for rawRoot in analysis.findDeleteUnsafeRoots {
            let token = rawRoot.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`()"))
            guard !token.isEmpty else { continue }
            guard let resolvedRoot = Self.canonicalizePath(token, relativeTo: worktree) else {
                return "Search root '\(token)' could not be safely resolved."
            }
            if isProtectedGitHooksPath(resolvedRoot, worktree: worktree)
                || directoryContainsGitHooks(resolvedRoot)
            {
                return "Running `find -delete` across .git/hooks without pruning .git is strictly prohibited."
            }
            if isInsideGitMetadataDir(resolvedRoot, worktree: worktree)
                || directoryContainsGitMetadata(resolvedRoot)
            {
                return "Running `find -delete` across .git metadata without pruning .git is strictly prohibited."
            }
        }

        return nil
    }

    private func analyzeMutatingWrites(in segment: ScannedShellSegment) -> MutatingWriteAnalysis {
        var analysis = MutatingWriteAnalysis()

        for token in segment.tokens {
            if case let .redirectionTarget(op) = token.kind,
               token.text != "/dev/null",
               op.contains(">")
            {
                let cleaned = ShellCommandScanner.normalizeUnquotedTokenText(token)
                if !cleaned.isEmpty {
                    analysis.writeTargets.append(cleaned)
                }
            }
        }

        guard !segment.parseFailed else {
            return analysis
        }

        let wordTokens = ShellCommandScanner.unwrappedCommandTokens(in: segment)
        guard let first = wordTokens.first else {
            return analysis
        }
        let baseCmd = URL(fileURLWithPath: first.text).lastPathComponent.lowercased()
        let args = Array(wordTokens.dropFirst())

        switch baseCmd {
        case "rm", "mkdir", "touch", "tee", "chmod":
            var endOfFlags = false
            var i = 0
            while i < args.count {
                let arg = args[i].text
                if !endOfFlags && arg == "--" {
                    endOfFlags = true
                    i += 1
                    continue
                }
                if !endOfFlags && arg.hasPrefix("-") && arg.count > 1 {
                    if baseCmd == "mkdir" && (arg == "-m" || arg == "--mode") {
                        i += 2
                        continue
                    }
                    if baseCmd == "touch" && (arg == "-d" || arg == "-t" || arg == "-r" || arg == "--date" || arg == "--reference") {
                        i += 2
                        continue
                    }
                    i += 1
                    continue
                }
                analysis.writeTargets.append(arg)
                if baseCmd == "rm" {
                    analysis.gitDirTargetCandidates.append(arg)
                    analysis.dirDeleteOrMoveCandidates.append(arg)
                }
                i += 1
            }

        case "cp", "ln":
            var endOfFlags = false
            var positionals: [String] = []
            var explicitDirs: [String] = []
            var i = 0
            while i < args.count {
                let arg = args[i].text
                if !endOfFlags && arg == "--" {
                    endOfFlags = true
                    i += 1
                    continue
                }
                if !endOfFlags && arg.hasPrefix("--") {
                    if arg == "--target-directory" {
                        i += 1
                        if i < args.count {
                            explicitDirs.append(args[i].text)
                            i += 1
                        }
                        continue
                    }
                    if arg.hasPrefix("--target-directory=") {
                        explicitDirs.append(String(arg.dropFirst("--target-directory=".count)))
                        i += 1
                        continue
                    }
                    i += 1
                    continue
                }
                if !endOfFlags && arg.hasPrefix("-") && arg.count > 1 {
                    if arg == "-t" {
                        i += 1
                        if i < args.count {
                            explicitDirs.append(args[i].text)
                            i += 1
                        }
                        continue
                    }
                    if arg.hasPrefix("-t") && arg.count > 2 {
                        explicitDirs.append(String(arg.dropFirst(2)))
                        i += 1
                        continue
                    }
                    i += 1
                    continue
                }
                positionals.append(arg)
                i += 1
            }
            analysis.writeTargets.append(contentsOf: explicitDirs)
            if baseCmd == "cp" {
                analysis.gitDirTargetCandidates.append(contentsOf: explicitDirs)
            }
            if let last = positionals.last {
                analysis.writeTargets.append(last)
                if baseCmd == "cp" {
                    analysis.gitDirTargetCandidates.append(last)
                }
            }

        case "mv":
            var endOfFlags = false
            var i = 0
            while i < args.count {
                let arg = args[i].text
                if !endOfFlags && arg == "--" {
                    endOfFlags = true
                    i += 1
                    continue
                }
                if !endOfFlags && arg.hasPrefix("--") {
                    if arg == "--target-directory" {
                        i += 1
                        if i < args.count {
                            let dir = args[i].text
                            analysis.writeTargets.append(dir)
                            analysis.gitDirTargetCandidates.append(dir)
                            i += 1
                        }
                        continue
                    }
                    if arg.hasPrefix("--target-directory=") {
                        let dir = String(arg.dropFirst("--target-directory=".count))
                        analysis.writeTargets.append(dir)
                        analysis.gitDirTargetCandidates.append(dir)
                        i += 1
                        continue
                    }
                    i += 1
                    continue
                }
                if !endOfFlags && arg.hasPrefix("-") && arg.count > 1 {
                    if arg == "-t" {
                        i += 1
                        if i < args.count {
                            let dir = args[i].text
                            analysis.writeTargets.append(dir)
                            analysis.gitDirTargetCandidates.append(dir)
                            i += 1
                        }
                        continue
                    }
                    if arg.hasPrefix("-t") && arg.count > 2 {
                        let dir = String(arg.dropFirst(2))
                        analysis.writeTargets.append(dir)
                        analysis.gitDirTargetCandidates.append(dir)
                        i += 1
                        continue
                    }
                    i += 1
                    continue
                }
                analysis.writeTargets.append(arg)
                analysis.gitDirTargetCandidates.append(arg)
                analysis.dirDeleteOrMoveCandidates.append(arg)
                i += 1
            }

        case "dd":
            for arg in args {
                if arg.text.hasPrefix("of=") {
                    analysis.writeTargets.append(String(arg.text.dropFirst(3)))
                }
            }

        case "sed":
            var inPlace = false
            var hasExplicitScript = false
            var seenScriptPositional = false
            var endOfFlags = false
            var i = 0
            var sedFiles: [String] = []
            while i < args.count {
                let arg = args[i].text
                if !endOfFlags && arg == "--" {
                    endOfFlags = true
                    i += 1
                    continue
                }
                if !endOfFlags && arg.hasPrefix("--") {
                    if arg == "--in-place" || arg.hasPrefix("--in-place=") {
                        inPlace = true
                    } else if arg == "--expression" {
                        hasExplicitScript = true
                        i += 2
                        continue
                    } else if arg.hasPrefix("--expression=") {
                        hasExplicitScript = true
                    } else if arg == "--file" {
                        hasExplicitScript = true
                        i += 2
                        continue
                    } else if arg.hasPrefix("--file=") {
                        hasExplicitScript = true
                    }
                    i += 1
                    continue
                }
                if !endOfFlags && arg.hasPrefix("-") && arg.count > 1 {
                    let chars = Array(arg.dropFirst())
                    var consumedNext = false
                    var sawStandaloneI = false
                    for (ci, c) in chars.enumerated() {
                        let rest = ci + 1 < chars.count ? String(chars[(ci + 1)...]) : nil
                        if c == "e" {
                            hasExplicitScript = true
                            if rest == nil || rest?.isEmpty == true { consumedNext = true }
                            break
                        }
                        if c == "f" {
                            hasExplicitScript = true
                            if rest == nil || rest?.isEmpty == true { consumedNext = true }
                            break
                        }
                        if c == "i" {
                            inPlace = true
                            if rest == nil || rest?.isEmpty == true { sawStandaloneI = true }
                            break
                        }
                    }
                    i += consumedNext ? 2 : 1
                    if sawStandaloneI, i < args.count, args[i].text.isEmpty, args[i].wasQuoted {
                        i += 1
                    }
                    continue
                }
                if !hasExplicitScript && !seenScriptPositional {
                    seenScriptPositional = true
                } else {
                    sedFiles.append(arg)
                }
                i += 1
            }
            if inPlace {
                analysis.writeTargets.append(contentsOf: sedFiles)
            }

        case "find":
            if let deleteIdx = args.firstIndex(where: { $0.text == "-delete" }) {
                var roots: [String] = []
                for arg in args {
                    if arg.text.hasPrefix("-") || arg.text == "!" || arg.text == "(" {
                        break
                    }
                    roots.append(arg.text)
                }
                if roots.isEmpty {
                    roots.append(".")
                }
                analysis.writeTargets.append(contentsOf: roots)

                var prunesGitBeforeDelete = false
                var matchedGitInCurrentClause = false
                var fi = 0
                while fi < deleteIdx {
                    let t = args[fi].text.lowercased()
                    if t == "-o" || t == "-or" || t == "," {
                        matchedGitInCurrentClause = false
                        fi += 1
                        continue
                    }
                    if t == "-name" || t == "-iname" || t == "-path" || t == "-ipath" {
                        if fi + 1 < deleteIdx {
                            let pat = args[fi + 1].text.lowercased()
                            if pat == ".git" || pat.contains("/.git") {
                                matchedGitInCurrentClause = true
                            }
                            fi += 2
                            continue
                        }
                    }
                    if t == "-prune" && matchedGitInCurrentClause {
                        prunesGitBeforeDelete = true
                        break
                    }
                    fi += 1
                }

                if !prunesGitBeforeDelete {
                    analysis.findDeleteUnsafeRoots.append(contentsOf: roots)
                    if args.contains(where: {
                        let lower = $0.text.lowercased()
                        return lower.contains(".git") || lower.contains("hooks")
                    }) {
                        analysis.findDeleteHasGitOrHooksOperand = true
                    }
                }
            }

        case "git":
            var gi = 0
            var subcommand: String?
            while gi < args.count {
                let tok = args[gi].text
                if tok == "-C" || tok == "-c" || tok == "--git-dir" || tok == "--work-tree"
                    || tok == "--namespace" || tok == "--exec-path" || tok == "--super-prefix"
                    || tok == "--config-env"
                {
                    gi += 2
                    continue
                }
                if tok.hasPrefix("-C") || tok.hasPrefix("-c") {
                    gi += 1
                    continue
                }
                if tok == "--" {
                    gi += 1
                    if gi < args.count {
                        subcommand = args[gi].text.lowercased()
                        gi += 1
                    }
                    break
                }
                if tok.hasPrefix("-") {
                    gi += 1
                    continue
                }
                subcommand = tok.lowercased()
                gi += 1
                break
            }

            if subcommand == "config" {
                var endOfFlags = false
                while gi < args.count {
                    let arg = args[gi].text
                    if !endOfFlags && arg == "--" {
                        endOfFlags = true
                        gi += 1
                        continue
                    }
                    if !endOfFlags && arg == "--file" {
                        if gi + 1 < args.count {
                            analysis.gitConfigFileTargets.append(args[gi + 1].text)
                            gi += 2
                        } else {
                            gi += 1
                        }
                        continue
                    }
                    if !endOfFlags && arg.hasPrefix("--file=") {
                        let val = String(arg.dropFirst("--file=".count))
                        if !val.isEmpty {
                            analysis.gitConfigFileTargets.append(val)
                        }
                        gi += 1
                        continue
                    }
                    if !endOfFlags && arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.count > 1 {
                        let chars = Array(arg.dropFirst())
                        var consumedNext = false
                        for (ci, c) in chars.enumerated() {
                            if c == "f" {
                                let rest = ci + 1 < chars.count ? String(chars[(ci + 1)...]) : nil
                                if let rest, !rest.isEmpty {
                                    analysis.gitConfigFileTargets.append(rest)
                                } else if gi + 1 < args.count {
                                    analysis.gitConfigFileTargets.append(args[gi + 1].text)
                                    consumedNext = true
                                }
                                break
                            }
                        }
                        gi += consumedNext ? 2 : 1
                        continue
                    }
                    gi += 1
                }
            }

        case "curl":
            let valueLongFlags: Set<String> = [
                "--url", "--request", "--header", "--data", "--data-raw", "--data-binary",
                "--data-urlencode", "--max-time", "--connect-timeout", "--write-out",
                "--user-agent", "--user", "--config", "--unix-socket", "--libcurl",
                "--upload-file", "--netrc-file", "--proxy", "--socks5", "--socks4",
            ]
            let outputLongFlags: Set<String> = [
                "--output", "--output-dir", "--dump-header",
                "--cookie-jar", "--trace", "--trace-ascii",
            ]
            let valueShortChars: Set<Character> = ["X", "H", "d", "m", "w", "A", "u", "K", "T", "x"]
            let outputShortChars: Set<Character> = ["o", "D", "c"]
            var endOfFlags = false
            var i = 0
            while i < args.count {
                let arg = args[i].text
                if !endOfFlags && arg == "--" {
                    endOfFlags = true
                    i += 1
                    continue
                }
                if !endOfFlags && arg.hasPrefix("--") {
                    if let eqIdx = arg.firstIndex(of: "=") {
                        let flag = String(arg[..<eqIdx])
                        let val = String(arg[arg.index(after: eqIdx)...])
                        if outputLongFlags.contains(flag), !val.isEmpty, val != "/dev/null" {
                            analysis.writeTargets.append(val)
                        }
                        i += 1
                        continue
                    }
                    if outputLongFlags.contains(arg) {
                        i += 1
                        if i < args.count {
                            let val = args[i].text
                            if !val.isEmpty, val != "/dev/null" {
                                analysis.writeTargets.append(val)
                            }
                            i += 1
                        }
                        continue
                    }
                    if valueLongFlags.contains(arg) {
                        i += 2
                        continue
                    }
                    i += 1
                    continue
                }
                if !endOfFlags && arg.hasPrefix("-") && arg.count > 1 {
                    let chars = Array(arg.dropFirst())
                    var consumedNext = false
                    for (ci, c) in chars.enumerated() {
                        let rest = ci + 1 < chars.count ? String(chars[(ci + 1)...]) : nil
                        if outputShortChars.contains(c) {
                            if let rest, !rest.isEmpty {
                                if rest != "/dev/null" {
                                    analysis.writeTargets.append(rest)
                                }
                            } else {
                                consumedNext = true
                                if i + 1 < args.count {
                                    let val = args[i + 1].text
                                    if !val.isEmpty, val != "/dev/null" {
                                        analysis.writeTargets.append(val)
                                    }
                                }
                            }
                            break
                        }
                        if valueShortChars.contains(c) {
                            if rest == nil || rest?.isEmpty == true {
                                consumedNext = true
                            }
                            break
                        }
                    }
                    i += consumedNext ? 2 : 1
                    continue
                }
                i += 1
            }

        default:
            break
        }

        return analysis
    }

    private func evaluateCommandLineSecurity(
        commandLine: String,
        worktree: URL,
        depth: Int
    ) -> (deniedReason: String?, sensitiveFileReason: String?) {
        if depth > ShellCommandScanner.maxRecursionDepth {
            let fallbackTokens = ShellCommandScanner.rawFallbackSplit(commandLine)
            if let deniedReason = checkGitHooksWriteViolations(
                analysis: Self.analyzeFallbackMutatingWrites(tokens: fallbackTokens),
                worktree: worktree
            ) {
                return (deniedReason, nil)
            }
            if let deniedReason = Self.checkDangerousGitConfigViolationInFallbackTokens(fallbackTokens) {
                return (deniedReason, nil)
            }
            if let deniedReason = checkCommandLinePathViolations(candidates: fallbackTokens, worktree: worktree) {
                return (deniedReason, nil)
            }
            return (nil, firstSensitiveFilename(in: fallbackTokens).map { "Command references sensitive file '\($0)'." })
        }

        let scanned = ShellCommandScanner.scanCommandLineWithRawSegments(commandLine, depth: depth)
        var sensitiveReason: String?

        for entry in scanned {
            let segment = entry.segment
            let (pathOperands, allRawTokens) = ShellCommandScanner.extractPathCandidates(in: segment)
            let fallbackTokens = segment.parseFailed
                ? (allRawTokens + ShellCommandScanner.rawFallbackSplit(entry.raw))
                : []

            let allowedURLs = Self.allowedURLOperands(for: segment)

            // Protected internal DB check ALWAYS runs across ALL raw tokens regardless of command role.
            let dbTokens = segment.parseFailed ? fallbackTokens : allRawTokens
            for rawToken in dbTokens {
                if !allowedURLs.contains(rawToken) && rawToken.contains("VibeArborInternal.noindex/db") {
                    return ("Command references protected database directory ('\(rawToken)').", nil)
                }
            }

            // Hard `.git/hooks` and `.git` metadata write guard (inviolable, even in `.yolo` mode).
            let hooksAnalysis = segment.parseFailed
                ? Self.analyzeFallbackMutatingWrites(tokens: fallbackTokens)
                : analyzeMutatingWrites(in: segment)
            if let hooksDenied = checkGitHooksWriteViolations(
                analysis: hooksAnalysis,
                worktree: worktree
            ) {
                return (hooksDenied, nil)
            }

            // Hard dangerous `git config` / `git -c` guard (inviolable, even in `.yolo` mode).
            if segment.parseFailed {
                if let gitConfigDenied = Self.checkDangerousGitConfigViolationInFallbackTokens(fallbackTokens) {
                    return (gitConfigDenied, nil)
                }
            } else {
                let (unwrapped, fromXargs) = ShellCommandScanner.unwrappedCommandWordsWithXargsFlag(in: segment)
                if let first = unwrapped.first,
                   URL(fileURLWithPath: first).lastPathComponent.lowercased() == "git",
                   let gitConfigDenied = Self.checkDangerousGitConfigViolation(in: unwrapped, fromXargs: fromXargs)
                {
                    return (gitConfigDenied, nil)
                }
            }

            // Path violation check: check pathOperands (or fail-closed across ALL raw tokens when parseFailed).
            let pathCandidates = segment.parseFailed ? fallbackTokens : pathOperands
            if let deniedReason = checkCommandLinePathViolations(
                candidates: pathCandidates,
                worktree: worktree,
                allowedURLTokens: allowedURLs
            ) {
                return (deniedReason, nil)
            }

            if sensitiveReason == nil,
               let sensitiveName = firstSensitiveFilename(
                   in: segment.parseFailed ? fallbackTokens : pathOperands,
                   allowedURLTokens: allowedURLs
               )
            {
                sensitiveReason = "Command references sensitive file '\(sensitiveName)'."
            }

            for sub in segment.commandSubstitutions {
                let subResult = evaluateCommandLineSecurity(commandLine: sub, worktree: worktree, depth: depth + 1)
                if let subDenied = subResult.deniedReason {
                    return (subDenied, nil)
                }
                if sensitiveReason == nil {
                    sensitiveReason = subResult.sensitiveFileReason
                }
            }
        }

        return (nil, sensitiveReason)
    }

    private func firstSensitiveFilename(in tokens: [String], allowedURLTokens: Set<String> = []) -> String? {
        for token in tokens {
            guard !allowedURLTokens.contains(token) else { continue }
            let name = URL(fileURLWithPath: token).lastPathComponent
            if isSensitiveFilename(name) {
                return name
            }
        }
        return nil
    }

    private func findDeniedHostInCommandLine(_ commandLine: String, worktreePath: String, depth: Int) -> String? {
        if depth > ShellCommandScanner.maxRecursionDepth {
            return findDeniedHost(inTokens: ShellCommandScanner.rawFallbackSplit(commandLine), worktreePath: worktreePath)
        }
        let segments = ShellCommandScanner.scanCommandLine(commandLine, depth: depth)
        for segment in segments {
            let tokens = segment.tokens.map(\.text)
            if let host = findDeniedHost(inTokens: tokens, worktreePath: worktreePath) {
                return host
            }
            for sub in segment.commandSubstitutions {
                if let host = findDeniedHostInCommandLine(sub, worktreePath: worktreePath, depth: depth + 1) {
                    return host
                }
            }
        }
        return nil
    }

    private func findDeniedHost(inTokens tokens: [String], worktreePath: String) -> String? {
        for rawToken in tokens where rawToken.contains("://") {
            let cleaned = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`()"))
            if let host = URL(string: cleaned)?.host,
               let normalized = Self.normalizeHost(host),
               isHostDenied(normalized, forWorktree: worktreePath)
            {
                return normalized
            }
        }
        return nil
    }

    private func checkCommandLinePathViolations(
        candidates: [String],
        worktree: URL,
        allowedURLTokens: Set<String> = []
    ) -> String? {
        for rawToken in candidates {
            var expanded: [String] = [rawToken]
            if let eqIdx = rawToken.firstIndex(of: "=") {
                let rhs = String(rawToken[rawToken.index(after: eqIdx)...])
                if !rhs.isEmpty {
                    expanded.append(rhs)
                }
            }
            if rawToken.hasPrefix("-"), !rawToken.hasPrefix("--"), !rawToken.contains("://"),
               let slashIdx = rawToken.firstIndex(of: "/")
            {
                expanded.append(String(rawToken[slashIdx...]))
            }

            for rawCandidate in expanded {
                let token = rawCandidate.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`()"))
                guard !token.isEmpty else { continue }
                if token == "/dev/null" || allowedURLTokens.contains(token) { continue }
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
        resolvedTarget: URL?,
        rules: [OmpApprovalRule],
        mode: OmpApprovalMode
    ) -> ACPPolicyEvaluation {
        let targets = CurlCommandParser.extractURLsAndHosts(fromSegment: segment)
        if targets.isEmpty {
            return evaluateWebFetch(host: nil, worktree: worktree, resolvedTarget: resolvedTarget, rules: rules, mode: mode)
        }

        var firstConfirmation: ACPPolicyEvaluation?
        for target in targets {
            let eval = evaluateWebFetch(host: target.host, worktree: worktree, resolvedTarget: resolvedTarget, rules: rules, mode: mode)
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
        resolvedTarget: URL?,
        rules: [OmpApprovalRule],
        mode: OmpApprovalMode
    ) -> ACPPolicyEvaluation {
        if let host {
            if isHostDenied(host, forWorktree: worktree.path) {
                return ACPPolicyEvaluation(
                    decision: .deny(reason: "Outbound web fetch to '\(host)' is denied for this worktree."),
                    isDestructive: false,
                    resolvedTargetPath: resolvedTarget?.path
                )
            }
            if mode == .yolo {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            if isHostApproved(host, forWorktree: worktree.path)
                || isToolApproved(.webFetch, forWorktree: worktree.path)
                || matchesCustomAllow(toolKind: .webFetch, host: host, rules: rules)
            {
                return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
            }
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(reason: "Outbound web fetch to '\(host)' requires confirmation."),
                isDestructive: false,
                resolvedTargetPath: resolvedTarget?.path
            )
        }

        if mode == .yolo {
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }
        if isToolApproved(.webFetch, forWorktree: worktree.path)
            || matchesCustomToolRule(toolKind: .webFetch, action: .allow, rules: rules) != nil
        {
            return ACPPolicyEvaluation(decision: .autoApprove, isDestructive: false, resolvedTargetPath: resolvedTarget?.path)
        }
        return ACPPolicyEvaluation(
            decision: .requireUserConfirmation(reason: "Outbound web fetch to 'external host' requires confirmation."),
            isDestructive: false,
            resolvedTargetPath: resolvedTarget?.path
        )
    }

    // MARK: - Custom OmpApprovalRule Evaluation

    private func enabledCustomRules() -> [OmpApprovalRule] {
        customRules().filter {
            $0.enabled && !$0.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func evaluateCustomDenyRules(
        _ action: ACPActionDescriptor,
        rules: [OmpApprovalRule],
        resolvedTarget: URL?
    ) -> ACPPolicyEvaluation? {
        if let matched = matchCustomRule(action: action, ruleAction: .deny, rules: rules) {
            return ACPPolicyEvaluation(
                decision: .deny(reason: "Denied by custom approval rule (\(matched.scope.displayName): '\(matched.pattern)')."),
                isDestructive: false,
                resolvedTargetPath: resolvedTarget?.path
            )
        }
        return nil
    }

    private func evaluateCustomAskRules(
        _ action: ACPActionDescriptor,
        rules: [OmpApprovalRule],
        resolvedTarget: URL?
    ) -> ACPPolicyEvaluation? {
        if let matched = matchCustomRule(action: action, ruleAction: .ask, rules: rules) {
            return ACPPolicyEvaluation(
                decision: .requireUserConfirmation(
                    reason: "Confirmation required by custom approval rule (\(matched.scope.displayName): '\(matched.pattern)')."
                ),
                isDestructive: false,
                resolvedTargetPath: resolvedTarget?.path
            )
        }
        return nil
    }

    private func matchCustomRule(
        action: ACPActionDescriptor,
        ruleAction: OmpApprovalRuleAction,
        rules: [OmpApprovalRule]
    ) -> OmpApprovalRule? {
        if let toolMatch = matchesCustomToolRule(toolKind: action.toolKind, action: ruleAction, rules: rules) {
            return toolMatch
        }

        if let cmd = action.commandLine?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cmd.isEmpty,
           action.toolKind == .runShell || action.toolKind == .gitCommand || action.toolKind == .bunCommand
        {
            let segments = splitShellSegments(cmd)
            for rule in rules where rule.action == ruleAction && rule.scope == .commandPrefix {
                if Self.matchesCommandPrefix(rule.pattern, command: cmd)
                    || segments.contains(where: { Self.matchesCommandPrefix(rule.pattern, command: $0) })
                {
                    return rule
                }
            }
        }

        let hosts = extractActionHosts(for: action)
        if !hosts.isEmpty {
            for rule in rules where rule.action == ruleAction && rule.scope == .domain {
                if hosts.contains(where: { Self.matchesDomainPattern(rule.pattern, host: $0) }) {
                    return rule
                }
            }
        }

        return nil
    }

    private func matchesCustomToolRule(
        toolKind: ACPToolKind,
        action ruleAction: OmpApprovalRuleAction,
        rules: [OmpApprovalRule]
    ) -> OmpApprovalRule? {
        rules.first {
            $0.action == ruleAction
                && $0.scope == .tool
                && Self.matchesToolPattern($0.pattern, toolKind: toolKind)
        }
    }

    private func matchesCustomAllow(
        toolKind: ACPToolKind,
        host: String?,
        rules: [OmpApprovalRule]
    ) -> Bool {
        if matchesCustomToolRule(toolKind: toolKind, action: .allow, rules: rules) != nil {
            return true
        }
        guard let host else { return false }
        return rules.contains {
            $0.action == .allow && $0.scope == .domain && Self.matchesDomainPattern($0.pattern, host: host)
        }
    }

    private func matchesCustomCommandAllow(
        segment: String,
        toolKind: ACPToolKind,
        rules: [OmpApprovalRule]
    ) -> Bool {
        if matchesCustomToolRule(toolKind: toolKind, action: .allow, rules: rules) != nil {
            return true
        }
        guard !segment.isEmpty else { return false }
        return rules.contains {
            $0.action == .allow && $0.scope == .commandPrefix && Self.matchesCommandPrefix($0.pattern, command: segment)
        }
    }

    private func extractActionHosts(for action: ACPActionDescriptor) -> [String] {
        var hosts: [String] = []
        if let rawHost = action.host, let normalized = Self.normalizeHost(rawHost) {
            hosts.append(normalized)
        }
        if action.toolKind == .webFetch || action.toolKind == .runShell {
            if let commandLine = action.commandLine {
                extractHostsFromCommandLine(commandLine, depth: 0, into: &hosts)
            }
            if action.toolKind == .webFetch,
               hosts.isEmpty,
               let fallback = Self.extractHost(fromCommandLine: action.commandLine)
            {
                hosts.append(fallback)
            }
        }
        return hosts
    }

    private func extractHostsFromCommandLine(_ commandLine: String, depth: Int, into hosts: inout [String]) {
        if depth > ShellCommandScanner.maxRecursionDepth {
            for rawToken in ShellCommandScanner.rawFallbackSplit(commandLine) where rawToken.contains("://") {
                let cleaned = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`()"))
                if let host = URL(string: cleaned)?.host, let normalized = Self.normalizeHost(host) {
                    hosts.append(normalized)
                }
            }
            return
        }

        let scanned = ShellCommandScanner.scanCommandLineWithRawSegments(commandLine, depth: depth)
        for entry in scanned {
            let segment = entry.segment
            let unwrapped = ShellCommandScanner.unwrappedCommandWords(in: segment)
            if let cmd = unwrapped.first, CurlCommandParser.isCurlBinary(cmd) {
                for target in CurlCommandParser.extractURLsAndHosts(fromSegment: Self.shellJoinForCurlParser(unwrapped)) {
                    if let host = target.host {
                        hosts.append(host)
                    }
                }
            } else if segment.parseFailed {
                let fallbackTokens = segment.tokens.map(\.text) + ShellCommandScanner.rawFallbackSplit(entry.raw)
                for rawToken in fallbackTokens where rawToken.contains("://") {
                    let cleaned = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`()"))
                    if let host = URL(string: cleaned)?.host, let normalized = Self.normalizeHost(host) {
                        hosts.append(normalized)
                    }
                }
            }

            for sub in segment.commandSubstitutions {
                extractHostsFromCommandLine(sub, depth: depth + 1, into: &hosts)
            }
        }
    }

    private static func shellJoinForCurlParser(_ tokens: [String]) -> String {
        tokens.map { token in
            var escaped = "\""
            escaped.reserveCapacity(token.count + 2)
            for ch in token {
                if ch == "\"" || ch == "\\" || ch == "$" {
                    escaped.append("\\")
                }
                escaped.append(ch)
            }
            escaped.append("\"")
            return escaped
        }.joined(separator: " ")
    }

    private static func allowedURLOperands(for segment: ScannedShellSegment) -> Set<String> {
        guard !segment.parseFailed else { return [] }
        let unwrapped = ShellCommandScanner.unwrappedCommandWords(in: segment)
        guard let rawCmd = unwrapped.first, !rawCmd.isEmpty else { return [] }
        let baseCmd = URL(fileURLWithPath: rawCmd).lastPathComponent.lowercased()

        if CurlCommandParser.isCurlBinary(baseCmd) {
            let targets = CurlCommandParser.extractURLsAndHosts(fromSegment: shellJoinForCurlParser(unwrapped))
            return Set(targets.map(\.url).filter { url in
                let lower = url.lowercased()
                return lower.contains("://") && !lower.hasPrefix("file://")
            })
        }

        if baseCmd == "git" {
            let gitURLSubcommands: Set<String> = ["clone", "fetch", "pull", "push", "remote", "ls-remote", "submodule"]
            if let sub = firstNonFlagGitToken(in: unwrapped), gitURLSubcommands.contains(sub) {
                var allowed: Set<String> = []
                for tok in unwrapped.dropFirst() {
                    let lower = tok.lowercased()
                    if lower.contains("://"), !lower.hasPrefix("file://") {
                        allowed.insert(tok)
                    }
                }
                return allowed
            }
        }

        return []
    }

    private static func matchesToolPattern(_ rawPattern: String, toolKind: ACPToolKind) -> Bool {
        let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !pattern.isEmpty else { return false }
        if pattern == toolKind.rawValue.lowercased() {
            return true
        }

        let resolvedAlias: ACPToolKind? = {
            switch pattern {
            case "read", "readfile", "read_file":
                return .readFile
            case "write", "writefile", "write_file":
                return .writeFile
            case "edit", "editfile", "edit_file", "editfilehashline":
                return .editFileHashline
            case "search", "grep", "find", "glob", "searchfiles", "search_files":
                return .searchFiles
            case "bash", "shell", "runshell", "run_shell":
                return .runShell
            case "git", "gitcommand", "git_command":
                return .gitCommand
            case "bun", "buncommand", "bun_command":
                return .bunCommand
            case "web_fetch", "webfetch":
                return .webFetch
            case "web_search", "websearch":
                return .webSearch
            case "browser", "browseraction", "browser_action":
                return .browserAction
            case "task", "subagent", "spawnsubagent", "spawn_subagent":
                return .spawnSubAgent
            default:
                return nil
            }
        }()

        return resolvedAlias == toolKind
    }

    private static func matchesCommandPrefix(_ rawPattern: String, command: String) -> Bool {
        let prefix = rawPattern.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let cmd = command.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !prefix.isEmpty, !cmd.isEmpty else { return false }
        if cmd == prefix {
            return true
        }
        guard cmd.hasPrefix(prefix) else { return false }
        let nextIndex = cmd.index(cmd.startIndex, offsetBy: prefix.count)
        return cmd[nextIndex].isWhitespace
    }

    private static func matchesDomainPattern(_ rawPattern: String, host: String) -> Bool {
        guard var pattern = normalizeHost(rawPattern) else { return false }
        while pattern.hasSuffix(".") {
            pattern.removeLast()
        }
        guard !pattern.isEmpty else { return false }

        if pattern.hasPrefix("*.") {
            let suffix = String(pattern.dropFirst(2))
            guard !suffix.isEmpty else { return false }
            return host.hasSuffix("." + suffix)
        }
        if pattern.hasPrefix(".") {
            let apex = String(pattern.dropFirst(1))
            guard !apex.isEmpty else { return false }
            return host == apex || host.hasSuffix("." + apex)
        }
        return host == pattern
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
        let segments = ShellCommandScanner.splitTopLevelSegments(raw)
        var foundHost: String?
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
            } else if !Self.safeReadOnlyBuiltins.contains(cmd) {
                return nil
            }
        }
        return foundHost
    }

    private func splitShellSegments(_ commandLine: String) -> [String] {
        ShellCommandScanner.splitTopLevelSegments(commandLine)
    }

    private func tokenizeCommand(_ commandLine: String) -> [String] {
        CurlCommandParser.shellSplitTokens(commandLine)
    }

    private static func firstNonFlagGitToken(in tokens: [String]) -> String? {
        var index = 0
        if let first = tokens.first,
           URL(fileURLWithPath: first).lastPathComponent.lowercased() == "git"
        {
            index = 1
        }
        while index < tokens.count {
            let token = tokens[index]
            if token == "-C" || token == "-c" || token == "--git-dir" || token == "--work-tree"
                || token == "--namespace" || token == "--exec-path" || token == "--super-prefix"
                || token == "--config-env"
            {
                index += 2
                continue
            }
            if token == "--" {
                index += 1
                if index < tokens.count {
                    return tokens[index].lowercased()
                }
                return nil
            }
            if token.hasPrefix("-") {
                index += 1
                continue
            }
            return token.lowercased()
        }
        return nil
    }

    // MARK: - Dangerous `git config` & `-c` Override Denylist

    /// Returns `true` if `key` is a security-sensitive git config key that could trigger command
    /// execution, hook hijacking, credential leakage, or repository metadata subversion.
    public static func isDangerousGitConfigKey(_ key: String) -> Bool {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }

        let exactKeys: Set<String> = [
            "core.hookspath",
            "core.pager",
            "core.editor",
            "core.sshcommand",
            "core.fsmonitor",
            "core.gitproxy",
            "core.askpass",
            "core.attributesfile",
            "core.excludesfile",
            "core.alternaterefscommand",
            "core.worktree",
            "core.bare",
            "core.filemode",
            "sequence.editor",
            "diff.external",
            "protocol.allow",
            "http.proxy",
            "http.sslcainfo",
            "http.sslverify",
            "http.cookiefile",
            "http.extraheader",
            "gpg.program",
            "web.browser",
        ]
        if exactKeys.contains(normalized) {
            return true
        }

        let prefixFamilies = [
            "credential.",
            "alias.",
            "filter.",
            "mergetool.",
            "difftool.",
            "include.",
            "includeif.",
            "sendemail.",
            "uploadpack.",
            "receive.",
            "browser.",
            "man.",
            "pager.",
        ]
        if prefixFamilies.contains(where: { normalized.hasPrefix($0) }) {
            return true
        }

        if let firstDot = normalized.firstIndex(of: "."),
           let lastDot = normalized.lastIndex(of: "."),
           firstDot < lastDot
        {
            let section = String(normalized[..<firstDot])
            let variable = String(normalized[normalized.index(after: lastDot)...])
            switch (section, variable) {
            case ("diff", "command"), ("diff", "textconv"):
                return true
            case ("merge", "driver"):
                return true
            case ("url", "insteadof"), ("url", "pushinsteadof"):
                return true
            case ("protocol", "allow"):
                return true
            case ("http", "proxy"),
                 ("http", "sslcainfo"),
                 ("http", "sslverify"),
                 ("http", "cookiefile"),
                 ("http", "extraheader"):
                return true
            case ("gpg", "program"):
                return true
            default:
                break
            }
        }

        return false
    }

    /// Returns `true` only for safe ephemeral `-c` pager overrides (`core.pager` / `pager.*` with
    /// built-in safe pager literals such as `cat`, `less`, `more`, boolean/empty values).
    public static func isSafeEphemeralPagerOverride(key: String, value: String) -> Bool {
        let normKey = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normKey == "core.pager" || normKey.hasPrefix("pager.") else {
            return false
        }
        let normVal = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowed: Set<String> = [
            "", "cat", "less", "more", "false", "true", "0", "1", "no", "yes", "off", "on",
        ]
        return allowed.contains(normVal)
    }

    private static let dangerousConfigSections: Set<String> = [
        "alias", "filter", "credential", "include", "includeif", "core", "diff",
        "merge", "url", "protocol", "http", "gpg", "pager", "sendemail",
        "uploadpack", "receive", "mergetool", "difftool", "browser", "man",
        "sequence", "web",
    ]

    private static func checkDangerousGitConfigOverrideRaw(_ rawOverride: String) -> String? {
        let key: String
        let value: String
        if let eqIdx = rawOverride.firstIndex(of: "=") {
            key = String(rawOverride[..<eqIdx])
            value = String(rawOverride[rawOverride.index(after: eqIdx)...])
        } else {
            key = rawOverride
            value = "true"
        }
        if isDangerousGitConfigKey(key) && !isSafeEphemeralPagerOverride(key: key, value: value) {
            return "Security-sensitive git config override '-c \(key)' is prohibited."
        }
        return nil
    }

    private static func checkDangerousGitConfigViolationInFallbackTokens(_ tokens: [String]) -> String? {
        let cleanedTokens = tokens.map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`()"))
        }
        let sawXargs = cleanedTokens.contains {
            !$0.isEmpty && URL(fileURLWithPath: $0).lastPathComponent.lowercased() == "xargs"
        }
        for index in cleanedTokens.indices {
            let tok = cleanedTokens[index]
            if !tok.isEmpty, URL(fileURLWithPath: tok).lastPathComponent.lowercased() == "git" {
                if let denied = checkDangerousGitConfigViolation(in: Array(cleanedTokens[index...]), fromXargs: sawXargs) {
                    return denied
                }
            }
        }
        return nil
    }

    private static func checkDangerousGitConfigViolation(in tokens: [String], fromXargs: Bool = false) -> String? {
        guard !tokens.isEmpty else { return nil }
        var index = 0
        if let first = tokens.first,
           URL(fileURLWithPath: first).lastPathComponent.lowercased() == "git"
        {
            index = 1
        }

        var subcommand: String?
        while index < tokens.count {
            let token = tokens[index]
            if token == "-c" {
                guard index + 1 < tokens.count else { break }
                if let denied = checkDangerousGitConfigOverrideRaw(tokens[index + 1]) {
                    return denied
                }
                index += 2
                continue
            }
            if token.hasPrefix("-c") && token.count > 2 {
                let raw = String(token.dropFirst(2))
                if let denied = checkDangerousGitConfigOverrideRaw(raw) {
                    return denied
                }
                index += 1
                continue
            }
            if token == "--config-env" {
                guard index + 1 < tokens.count else { break }
                let raw = tokens[index + 1]
                let key = raw.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? raw
                if isDangerousGitConfigKey(key) {
                    return "Security-sensitive git config override '--config-env \(key)' is prohibited."
                }
                index += 2
                continue
            }
            if token.hasPrefix("--config-env=") {
                let raw = String(token.dropFirst("--config-env=".count))
                let key = raw.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? raw
                if isDangerousGitConfigKey(key) {
                    return "Security-sensitive git config override '--config-env=\(key)' is prohibited."
                }
                index += 1
                continue
            }
            if token == "-C" || token == "--git-dir" || token == "--work-tree"
                || token == "--namespace" || token == "--exec-path" || token == "--super-prefix"
            {
                index += 2
                continue
            }
            if token.hasPrefix("-C") && token.count > 2 {
                index += 1
                continue
            }
            if token == "--" {
                index += 1
                if index < tokens.count {
                    subcommand = tokens[index].lowercased()
                    index += 1
                }
                break
            }
            if token.hasPrefix("-") {
                index += 1
                continue
            }
            subcommand = token.lowercased()
            index += 1
            break
        }

        guard subcommand == "config" else {
            return nil
        }

        var hasEdit = false
        var hasRenameOrRemoveSection = false
        var hasMutatingFlag = false
        var hasReadOnlyFlag = false
        var positionals: [String] = []
        var endOfFlags = false

        let valueLongFlags: Set<String> = [
            "--file", "--blob", "--type", "--default", "--comment", "--value",
        ]

        var i = index
        while i < tokens.count {
            let arg = tokens[i]
            if !endOfFlags && arg == "--" {
                endOfFlags = true
                i += 1
                continue
            }
            if !endOfFlags && arg.hasPrefix("--") {
                if let eqIdx = arg.firstIndex(of: "=") {
                    let flag = String(arg[..<eqIdx])
                    if flag == "--get" || flag == "--get-all" || flag == "--get-regexp" || flag == "--get-urlmatch" {
                        hasReadOnlyFlag = true
                    }
                    i += 1
                    continue
                }
                switch arg {
                case "--edit":
                    hasEdit = true
                case "--rename-section", "--remove-section":
                    hasRenameOrRemoveSection = true
                case "--unset", "--unset-all", "--replace-all", "--add":
                    hasMutatingFlag = true
                case "--get", "--get-all", "--get-regexp", "--get-urlmatch", "--list":
                    hasReadOnlyFlag = true
                case let f where valueLongFlags.contains(f):
                    i += 2
                    continue
                default:
                    break
                }
                i += 1
                continue
            }
            if !endOfFlags && arg.hasPrefix("-") && arg.count > 1 {
                let chars = Array(arg.dropFirst())
                var consumedNext = false
                for (ci, c) in chars.enumerated() {
                    let rest = ci + 1 < chars.count ? String(chars[(ci + 1)...]) : nil
                    switch c {
                    case "e":
                        hasEdit = true
                    case "l":
                        hasReadOnlyFlag = true
                    case "f":
                        if rest == nil || rest?.isEmpty == true {
                            consumedNext = true
                        }
                    default:
                        break
                    }
                    if consumedNext || (c == "f" && rest != nil && rest?.isEmpty == false) {
                        break
                    }
                }
                i += consumedNext ? 2 : 1
                continue
            }
            positionals.append(arg)
            i += 1
        }

        if hasEdit {
            return "Running `git config --edit` is strictly prohibited."
        }

        if hasRenameOrRemoveSection {
            for section in positionals {
                let sectionNorm = section.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let baseSection = sectionNorm.split(separator: ".", maxSplits: 1).first.map(String.init) ?? sectionNorm
                if dangerousConfigSections.contains(baseSection) {
                    return "Modifying security-sensitive git config section '\(section)' is prohibited."
                }
            }
            return nil
        }

        // Git 2.46+ `git config <subcommand>` forms (`set`, `unset`, `get`, `list`, `edit`)
        if !hasMutatingFlag && !hasReadOnlyFlag, let firstPos = positionals.first?.lowercased() {
            switch firstPos {
            case "edit":
                return "Running `git config edit` is strictly prohibited."
            case "list", "get":
                return nil
            case "unset":
                if positionals.count >= 2, isDangerousGitConfigKey(positionals[1]) {
                    return "Modifying security-sensitive git config key '\(positionals[1])' is prohibited."
                }
                return nil
            case "set":
                if positionals.count >= (fromXargs ? 2 : 3), isDangerousGitConfigKey(positionals[1]) {
                    return "Modifying security-sensitive git config key '\(positionals[1])' is prohibited."
                }
                return nil
            default:
                break
            }
        }

        let isMutating = hasMutatingFlag || (!hasReadOnlyFlag && positionals.count >= (fromXargs ? 1 : 2))
        if isMutating, let key = positionals.first, isDangerousGitConfigKey(key) {
            return "Modifying security-sensitive git config key '\(key)' is prohibited."
        }

        return nil
    }
}
