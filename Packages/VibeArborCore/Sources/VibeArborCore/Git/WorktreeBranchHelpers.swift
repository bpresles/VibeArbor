import Foundation

/// Conventional branch prefix options offered in the worktree-first creation flow.
public enum WorktreeBranchType: String, CaseIterable, Identifiable, Sendable {
    case feature
    case fix
    case hotfix
    case chore
    case refactor
    case docs
    case test
    case release

    public var id: String { rawValue }

    public var prefix: String {
        switch self {
        case .feature: "feat"
        case .fix: "fix"
        case .hotfix: "hotfix"
        case .chore: "chore"
        case .refactor: "refactor"
        case .docs: "docs"
        case .test: "test"
        case .release: "release"
        }
    }

    public var displayName: String {
        switch self {
        case .feature: "Feature (feat/)"
        case .fix: "Fix (fix/)"
        case .hotfix: "Hotfix (hotfix/)"
        case .chore: "Chore (chore/)"
        case .refactor: "Refactor (refactor/)"
        case .docs: "Docs (docs/)"
        case .test: "Test (test/)"
        case .release: "Release (release/)"
        }
    }
}

/// Selectable local or remote Git branch descriptor for worktree creation.
public struct GitBranchOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let fullRefName: String
    public let localBranchName: String
    public let remoteName: String?
    public let isRemote: Bool
    public let isCurrentHead: Bool
    public let isCheckedOutInWorktree: Bool

    public init(
        id: String? = nil,
        name: String,
        fullRefName: String,
        localBranchName: String,
        remoteName: String? = nil,
        isRemote: Bool,
        isCurrentHead: Bool = false,
        isCheckedOutInWorktree: Bool = false
    ) {
        self.id = id ?? (isRemote ? "remote:\(name)" : "local:\(name)")
        self.name = name
        self.fullRefName = fullRefName
        self.localBranchName = localBranchName
        self.remoteName = remoteName
        self.isRemote = isRemote
        self.isCurrentHead = isCurrentHead
        self.isCheckedOutInWorktree = isCheckedOutInWorktree
    }
}

/// Pure helpers for worktree folder sanitization, conventional branch naming, and `git branch -a` parsing.
public enum WorktreeBranchNaming {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Converts an arbitrary worktree name into a Git-safe lowercase branch slug.
    public static func slugifyForBranch(_ raw: String) -> String {
        let folded = raw
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: posixLocale)
            .lowercased()

        var replaced = replaceRuns(in: folded) { scalar in
            let v = scalar.value
            return (v >= 97 && v <= 122) // a-z
                || (v >= 48 && v <= 57) // 0-9
                || v == 46 // .
                || v == 95 // _
                || v == 45 // -
        }

        replaced = collapseDoubleDotsAndHyphens(replaced)
        replaced = trimEdgeCharacters(replaced, characters: CharacterSet(charactersIn: "-._"))

        while replaced.hasSuffix(".lock") {
            replaced = String(replaced.dropLast(".lock".count))
            replaced = trimEdgeCharacters(replaced, characters: CharacterSet(charactersIn: "-._"))
        }

        return replaced
    }

    /// Builds `<type.prefix>/<slug>`, returning `""` when the slugified worktree name is empty.
    public static func conventionalBranchName(type: WorktreeBranchType, worktreeName: String) -> String {
        let slug = slugifyForBranch(worktreeName)
        guard !slug.isEmpty else { return "" }
        return "\(type.prefix)/\(slug)"
    }

    /// Updates the branch type prefix when `hasManualEdit` is false or when `currentBranch` starts with a known prefix.
    public static func updatingBranchType(
        in currentBranch: String,
        to newType: WorktreeBranchType,
        worktreeName: String,
        hasManualEdit: Bool
    ) -> String {
        guard hasManualEdit else {
            return conventionalBranchName(type: newType, worktreeName: worktreeName)
        }
        for candidate in WorktreeBranchType.allCases {
            let prefixWithSlash = "\(candidate.prefix)/"
            if currentBranch.hasPrefix(prefixWithSlash) {
                let suffix = currentBranch.dropFirst(prefixWithSlash.count)
                return "\(newType.prefix)/\(suffix)"
            }
        }
        return currentBranch
    }

    /// Sanitizes user input into a safe single-component worktree directory name (preserving case).
    public static func worktreeFolderName(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let folded = trimmed.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: posixLocale)
        var replaced = replaceRuns(in: folded) { scalar in
            let v = scalar.value
            return (v >= 65 && v <= 90) // A-Z
                || (v >= 97 && v <= 122) // a-z
                || (v >= 48 && v <= 57) // 0-9
                || v == 46 // .
                || v == 95 // _
                || v == 45 // -
        }

        replaced = collapseDoubleDotsAndHyphens(replaced)
        replaced = trimEdgeCharacters(replaced, characters: CharacterSet(charactersIn: "-."))
        return replaced
    }

    /// Converts an existing branch's local name into a folder-safe default worktree name.
    public static func defaultWorktreeName(forBranch option: GitBranchOption) -> String {
        worktreeFolderName(from: option.localBranchName)
    }

    /// Parses `git branch -a` output into sorted, deduplicated `GitBranchOption` entries.
    public static func parseGitBranchAllOutput(
        _ stdout: String,
        checkedOutBranches: Set<String> = [],
        knownRemotes: [String] = []
    ) -> [GitBranchOption] {
        var byID: [String: GitBranchOption] = [:]
        let sortedRemotes = knownRemotes
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }

        for rawLine in stdout.components(separatedBy: .newlines) {
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty else { continue }

            var isCurrentHead = false
            var entry = trimmedLine
            if entry.hasPrefix("* ") {
                isCurrentHead = true
                entry = String(entry.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if entry.hasPrefix("+ ") {
                entry = String(entry.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            }

            if entry.isEmpty
                || entry.contains(" -> ")
                || entry == "HEAD"
                || entry.hasPrefix("(HEAD detached")
                || entry.hasSuffix("/HEAD")
            {
                continue
            }

            let option: GitBranchOption
            if entry.hasPrefix("refs/remotes/") || entry.hasPrefix("remotes/") {
                let remoteDisplay: String
                if entry.hasPrefix("refs/remotes/") {
                    remoteDisplay = String(entry.dropFirst("refs/remotes/".count))
                } else {
                    remoteDisplay = String(entry.dropFirst("remotes/".count))
                }
                guard !remoteDisplay.isEmpty, !remoteDisplay.hasSuffix("/HEAD") else { continue }

                let remoteName: String
                let localBranchName: String
                if let matchedRemote = sortedRemotes.first(where: { remoteDisplay.hasPrefix("\($0)/") }) {
                    remoteName = matchedRemote
                    localBranchName = String(remoteDisplay.dropFirst(matchedRemote.count + 1))
                } else {
                    let parts = remoteDisplay.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
                    guard parts.count == 2 else { continue }
                    remoteName = String(parts[0])
                    localBranchName = String(parts[1])
                }
                guard !remoteName.isEmpty, !localBranchName.isEmpty, localBranchName != "HEAD" else {
                    continue
                }

                option = GitBranchOption(
                    id: "remote:\(remoteDisplay)",
                    name: remoteDisplay,
                    fullRefName: "remotes/\(remoteDisplay)",
                    localBranchName: localBranchName,
                    remoteName: remoteName,
                    isRemote: true,
                    isCurrentHead: false,
                    isCheckedOutInWorktree: checkedOutBranches.contains(localBranchName)
                )
            } else {
                let localName: String
                if entry.hasPrefix("refs/heads/") {
                    localName = String(entry.dropFirst("refs/heads/".count))
                } else {
                    localName = entry
                }
                guard !localName.isEmpty else { continue }

                option = GitBranchOption(
                    id: "local:\(localName)",
                    name: localName,
                    fullRefName: localName,
                    localBranchName: localName,
                    remoteName: nil,
                    isRemote: false,
                    isCurrentHead: isCurrentHead,
                    isCheckedOutInWorktree: checkedOutBranches.contains(localName)
                )
            }

            if let existing = byID[option.id] {
                if option.isCurrentHead && !existing.isCurrentHead {
                    byID[option.id] = option
                }
            } else {
                byID[option.id] = option
            }
        }

        return byID.values.sorted { lhs, rhs in
            if lhs.isRemote != rhs.isRemote {
                return !lhs.isRemote && rhs.isRemote
            }
            if !lhs.isRemote && lhs.isCurrentHead != rhs.isCurrentHead {
                return lhs.isCurrentHead && !rhs.isCurrentHead
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// Case-insensitive filter across branch name, local branch name, and remote name.
    public static func filterBranches(_ branches: [GitBranchOption], query: String) -> [GitBranchOption] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return branches }

        return branches.filter { option in
            option.name.localizedCaseInsensitiveContains(trimmed)
                || option.localBranchName.localizedCaseInsensitiveContains(trimmed)
                || (option.remoteName?.localizedCaseInsensitiveContains(trimmed) == true)
        }
    }

    // MARK: - Private Normalization Helpers

    private static func replaceRuns(
        in input: String,
        keeping predicate: (UnicodeScalar) -> Bool
    ) -> String {
        var result = String()
        result.reserveCapacity(input.unicodeScalars.count)
        var inReplacementRun = false

        for scalar in input.unicodeScalars {
            if predicate(scalar) {
                result.unicodeScalars.append(scalar)
                inReplacementRun = false
            } else if !inReplacementRun {
                result.append("-")
                inReplacementRun = true
            }
        }
        return result
    }

    private static func collapseDoubleDotsAndHyphens(_ input: String) -> String {
        var output = input
        while output.contains("..") {
            output = output.replacingOccurrences(of: "..", with: "-")
        }
        while output.contains("--") {
            output = output.replacingOccurrences(of: "--", with: "-")
        }
        return output
    }

    private static func trimEdgeCharacters(_ input: String, characters: CharacterSet) -> String {
        input.trimmingCharacters(in: characters)
    }
}
