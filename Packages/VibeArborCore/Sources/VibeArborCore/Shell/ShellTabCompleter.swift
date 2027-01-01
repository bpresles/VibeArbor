import Foundation
import VibeArborContracts

/// Structured result of a zsh-style tab completion pass.
public struct ShellCompletionResult: Sendable, Equatable {
    public let replacementStart: Int
    public let replacementEnd: Int
    public let insertedText: String
    public let candidates: [String]
    public let commonPrefix: String
    public let isUniqueMatch: Bool

    public init(
        replacementStart: Int,
        replacementEnd: Int,
        insertedText: String,
        candidates: [String],
        commonPrefix: String,
        isUniqueMatch: Bool
    ) {
        self.replacementStart = replacementStart
        self.replacementEnd = replacementEnd
        self.insertedText = insertedText
        self.candidates = candidates
        self.commonPrefix = commonPrefix
        self.isUniqueMatch = isUniqueMatch
    }
}

/// Cross-platform zsh-style command, subcommand, and filesystem path tab completer.
public enum ShellTabCompleter {
    private static let commands: [String] = [
        "bun", "cat", "cd", "clear", "cp", "echo", "env", "exit", "export",
        "find", "git", "grep", "head", "help", "history", "less", "ls", "mkdir",
        "more", "mv", "omp", "pwd", "rm", "ssh-keygen", "tail", "touch", "unset",
        "varbor", "wc",
    ]

    private static let subcommands: [String: [String]] = [
        "git": [
            "add", "branch", "cat-file", "checkout", "cherry-pick", "clean", "clone",
            "commit", "config", "diff", "diff-tree", "fetch", "init", "log", "ls-files",
            "ls-tree", "merge", "merge-base", "pull", "push", "rebase", "remote",
            "restore", "rev-list", "rev-parse", "show", "stash", "status", "switch",
            "tag", "worktree",
        ],
        "varbor": [
            "agents", "browser", "notifications", "panes",
            "sessions", "snapshot", "tasks", "terminals", "workspaces",
        ],
        "omp": [
            "--approval-mode", "--help", "--yolo", "ask", "status", "tui", "version",
        ],
        "bun": [
            "--version", "build", "eval", "install", "run", "test",
        ],
        "ssh-keygen": [
            "--help", "-C", "-l", "-t", "list",
        ],
    ]

    /// Computes completion candidates and replacement bounds for `line` at `cursorOffset`.
    public static func complete(
        line: String,
        cursorOffset: Int,
        cwd: String,
        fileManager: FileManager = .default
    ) -> ShellCompletionResult {
        let clampedCursor = max(0, min(cursorOffset, line.count))
        let cursorIndex = line.index(line.startIndex, offsetBy: clampedCursor)
        let prefixToCursor = String(line[..<cursorIndex])

        let parsed = parseTokens(in: prefixToCursor)
        let tokenIndex = parsed.previousTokens.count
        let activeRaw = parsed.activeToken
        let start = parsed.activeStartOffset
        let end = clampedCursor

        let candidates: [String]
        if tokenIndex == 0 {
            if isExplicitPathPrefix(activeRaw) {
                candidates = completePaths(prefix: activeRaw, cwd: cwd, fileManager: fileManager)
            } else {
                candidates = commands
                    .filter { $0.hasPrefix(activeRaw) }
                    .sorted()
            }
        } else if tokenIndex == 1 {
            let cmd = parsed.previousTokens[0]
            if isExplicitPathPrefix(activeRaw) {
                candidates = completePaths(prefix: activeRaw, cwd: cwd, fileManager: fileManager)
            } else if let knownSubs = subcommands[cmd] {
                let subMatches = knownSubs
                    .filter { $0.hasPrefix(activeRaw) }
                    .sorted()
                if !subMatches.isEmpty {
                    candidates = subMatches
                } else {
                    candidates = completePaths(prefix: activeRaw, cwd: cwd, fileManager: fileManager)
                }
            } else {
                candidates = completePaths(prefix: activeRaw, cwd: cwd, fileManager: fileManager)
            }
        } else if tokenIndex >= 2, parsed.previousTokens.first == "omp" {
            if parsed.previousTokens.last == "--approval-mode" {
                candidates = OmpApprovalMode.allCases
                    .map(\.rawValue)
                    .filter { $0.hasPrefix(activeRaw) }
                    .sorted()
            } else if parsed.previousTokens == ["omp", "tui"], !isExplicitPathPrefix(activeRaw) {
                let tuiFlags = ["--approval-mode", "--yolo"]
                    .filter { $0.hasPrefix(activeRaw) }
                    .sorted()
                if !tuiFlags.isEmpty {
                    candidates = tuiFlags
                } else {
                    candidates = completePaths(prefix: activeRaw, cwd: cwd, fileManager: fileManager)
                }
            } else {
                candidates = completePaths(prefix: activeRaw, cwd: cwd, fileManager: fileManager)
            }
        } else {
            candidates = completePaths(prefix: activeRaw, cwd: cwd, fileManager: fileManager)
        }

        guard !candidates.isEmpty else {
            return ShellCompletionResult(
                replacementStart: start,
                replacementEnd: end,
                insertedText: "",
                candidates: [],
                commonPrefix: "",
                isUniqueMatch: false
            )
        }

        let commonPrefix = longestCommonPrefix(candidates)
        let isUniqueMatch = candidates.count == 1
        let insertedText: String
        if isUniqueMatch, let sole = candidates.first {
            insertedText = sole.hasSuffix("/") ? sole : sole + " "
        } else {
            insertedText = commonPrefix
        }

        return ShellCompletionResult(
            replacementStart: start,
            replacementEnd: end,
            insertedText: insertedText,
            candidates: candidates,
            commonPrefix: commonPrefix,
            isUniqueMatch: isUniqueMatch
        )
    }

    /// Returns the remaining suffix of the most recent history entry starting with `line`, if longer than `line`.
    public static func historyAutosuggestion(line: String, history: [String]) -> String? {
        guard !line.isEmpty else { return nil }
        for entry in history.reversed() {
            if entry.hasPrefix(line), entry.count > line.count {
                return String(entry.dropFirst(line.count))
            }
        }
        return nil
    }

    // MARK: - Helpers

    private static func isExplicitPathPrefix(_ token: String) -> Bool {
        token.hasPrefix("./") || token.hasPrefix("../") || token.hasPrefix("/")
    }

    private struct ParsedTokens {
        let previousTokens: [String]
        let activeToken: String
        let activeStartOffset: Int
    }

    private static func parseTokens(in input: String) -> ParsedTokens {
        var previous: [String] = []
        var current = ""
        var currentStartOffset = 0
        var isEscaped = false
        var activeQuote: Character?
        var inToken = false
        var offset = 0

        for ch in input {
            if isEscaped {
                if !inToken {
                    inToken = true
                    currentStartOffset = max(0, offset - 1)
                }
                current.append("\\")
                current.append(ch)
                isEscaped = false
            } else if ch == "\\", activeQuote != "'" {
                if !inToken {
                    inToken = true
                    currentStartOffset = offset
                }
                isEscaped = true
            } else if let quote = activeQuote {
                current.append(ch)
                if ch == quote {
                    activeQuote = nil
                }
            } else if ch == "\"" || ch == "'" {
                if !inToken {
                    inToken = true
                    currentStartOffset = offset
                }
                activeQuote = ch
                current.append(ch)
            } else if ch.isWhitespace {
                if inToken {
                    previous.append(current)
                    current = ""
                    inToken = false
                }
                currentStartOffset = offset + 1
            } else {
                if !inToken {
                    inToken = true
                    currentStartOffset = offset
                }
                current.append(ch)
            }
            offset += 1
        }

        if isEscaped {
            current.append("\\")
        }

        return ParsedTokens(
            previousTokens: previous,
            activeToken: inToken ? current : "",
            activeStartOffset: inToken ? currentStartOffset : offset
        )
    }

    private static func completePaths(
        prefix rawPrefix: String,
        cwd: String,
        fileManager: FileManager
    ) -> [String] {
        let leadingQuote: Character?
        let unescapedPrefix: String
        if let first = rawPrefix.first, first == "\"" || first == "'" {
            leadingQuote = first
            let dropped = String(rawPrefix.dropFirst())
            if first == "\"" {
                unescapedPrefix = dropped
                    .replacingOccurrences(of: "\\\"", with: "\"")
                    .replacingOccurrences(of: "\\\\", with: "\\")
            } else {
                unescapedPrefix = dropped
            }
        } else {
            leadingQuote = nil
            unescapedPrefix = rawPrefix.replacingOccurrences(of: "\\ ", with: " ")
        }

        let dirPrefix: String
        let namePrefix: String
        if let lastSlash = unescapedPrefix.lastIndex(of: "/") {
            let afterSlash = unescapedPrefix.index(after: lastSlash)
            dirPrefix = String(unescapedPrefix[..<afterSlash])
            namePrefix = String(unescapedPrefix[afterSlash...])
        } else {
            dirPrefix = ""
            namePrefix = unescapedPrefix
        }

        let searchDirURL: URL
        if dirPrefix.hasPrefix("/") {
            searchDirURL = URL(fileURLWithPath: dirPrefix, isDirectory: true)
        } else if dirPrefix.isEmpty {
            searchDirURL = URL(fileURLWithPath: cwd, isDirectory: true)
        } else {
            searchDirURL = URL(fileURLWithPath: cwd, isDirectory: true)
                .appendingPathComponent(dirPrefix, isDirectory: true)
        }

        guard let entries = try? fileManager.contentsOfDirectory(atPath: searchDirURL.path) else {
            return []
        }

        let includeHidden = namePrefix.hasPrefix(".")
        var matches: [String] = []

        for entry in entries {
            if entry.hasPrefix("."), !includeHidden {
                continue
            }
            guard entry.hasPrefix(namePrefix) else {
                continue
            }

            let entryURL = searchDirURL.appendingPathComponent(entry, isDirectory: false)
            var isDir: ObjCBool = false
            _ = fileManager.fileExists(atPath: entryURL.path, isDirectory: &isDir)

            let rawCandidate = dirPrefix + entry + (isDir.boolValue ? "/" : "")
            let formattedCandidate: String
            if let quote = leadingQuote {
                let body = quote == "\""
                    ? rawCandidate
                        .replacingOccurrences(of: "\\", with: "\\\\")
                        .replacingOccurrences(of: "\"", with: "\\\"")
                    : rawCandidate
                formattedCandidate = isDir.boolValue
                    ? "\(quote)\(body)"
                    : "\(quote)\(body)\(quote)"
            } else {
                formattedCandidate = rawCandidate.replacingOccurrences(of: " ", with: "\\ ")
            }
            matches.append(formattedCandidate)
        }

        return matches.sorted()
    }

    private static func longestCommonPrefix(_ strings: [String]) -> String {
        guard let first = strings.first else { return "" }
        var prefix = first
        for item in strings.dropFirst() {
            while !item.hasPrefix(prefix) {
                prefix.removeLast()
                if prefix.isEmpty { return "" }
            }
        }
        return prefix
    }
}
