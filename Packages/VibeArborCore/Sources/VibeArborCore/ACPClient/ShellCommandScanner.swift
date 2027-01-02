import Foundation

/// A lexed shell token with quoting and redirection role metadata.
struct ScannedShellToken: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case word
        case redirectionTarget(op: String)
        case fdDuplication
    }

    let text: String
    let wasQuoted: Bool
    let wasSingleQuoted: Bool
    let kind: Kind
}

/// A top-level shell command segment produced by `ShellCommandScanner`.
struct ScannedShellSegment: Sendable, Equatable {
    let tokens: [ScannedShellToken]
    let commandSubstitutions: [String]
    let hasUnquotedRedirection: Bool
    let hasUnquotedCommandSubst: Bool
    let parseFailed: Bool
}

/// Quote- and substitution-aware shell command scanner used by `ACPPermissionPolicy`.
///
/// Splits a shell command line into top-level segments, preserves quoting metadata, tracks
/// unquoted/double-quoted command substitutions and unquoted redirections, and extracts
/// conservative path operands per command allowlist (fail-closed for all unknown commands).
enum ShellCommandScanner {
    static let maxRecursionDepth = 8

    static func scanCommandLine(_ commandLine: String) -> [ScannedShellSegment] {
        scanCommandLine(commandLine, depth: 0)
    }

    static func scanCommandLine(_ commandLine: String, depth: Int) -> [ScannedShellSegment] {
        scanCommandLineWithRawSegments(commandLine, depth: depth).map(\.segment)
    }

    /// Splits `commandLine` into top-level segments outside quotes and command substitutions.
    static func splitTopLevelSegments(_ commandLine: String) -> [String] {
        scanCommandLineWithRawSegments(commandLine, depth: 0).map(\.raw)
    }

    static func scanCommandLineWithRawSegments(
        _ commandLine: String,
        depth: Int = 0
    ) -> [(raw: String, segment: ScannedShellSegment)] {
        let trimmed = commandLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if depth > maxRecursionDepth {
            let fallbackTokens = rawFallbackSplit(trimmed).map {
                ScannedShellToken(text: $0, wasQuoted: false, wasSingleQuoted: false, kind: .word)
            }
            return [(
                raw: trimmed,
                segment: ScannedShellSegment(
                    tokens: fallbackTokens,
                    commandSubstitutions: [],
                    hasUnquotedRedirection: false,
                    hasUnquotedCommandSubst: true,
                    parseFailed: true
                )
            )]
        }

        let chars = Array(commandLine)
        var i = 0
        var results: [(raw: String, segment: ScannedShellSegment)] = []

        var segStart = 0
        var tokens: [ScannedShellToken] = []
        var commandSubstitutions: [String] = []
        var hasUnquotedRedirection = false
        var hasUnquotedCommandSubst = false
        var parseFailed = false

        enum CaseScanState: Equatable {
            case expectingWord
            case expectingIn
            case expectingPatternOrEsac
            case inPattern
            case inBody
        }
        var caseStack: [CaseScanState] = []

        var pendingRedirectionOp: String?
        var currentText = ""
        var hasTokenStarted = false
        var sawSingleQuote = false
        var sawDoubleQuote = false
        var sawAnsiCQuote = false
        var sawUnquoted = false

        func resetTokenState() {
            currentText = ""
            hasTokenStarted = false
            sawSingleQuote = false
            sawDoubleQuote = false
            sawAnsiCQuote = false
            sawUnquoted = false
        }

        func emitSilentSubstOrFailureSegment(upTo endIndex: Int) {
            guard !commandSubstitutions.isEmpty || hasUnquotedCommandSubst || parseFailed else {
                return
            }
            let rawSlice = String(chars[segStart..<endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            results.append((
                raw: rawSlice,
                segment: ScannedShellSegment(
                    tokens: [],
                    commandSubstitutions: commandSubstitutions,
                    hasUnquotedRedirection: false,
                    hasUnquotedCommandSubst: hasUnquotedCommandSubst,
                    parseFailed: parseFailed
                )
            ))
            commandSubstitutions = []
            hasUnquotedCommandSubst = false
            parseFailed = false
        }

        func isCompoundPrefixOnly(_ toks: [ScannedShellToken]) -> Bool {
            let prefixes: Set<String> = ["then", "do", "else", "elif", "{", "!"]
            return toks.allSatisfy { !$0.wasQuoted && $0.kind == .word && prefixes.contains($0.text) }
        }

        func flushToken() {
            guard hasTokenStarted || !currentText.isEmpty else { return }
            let wasQuoted = sawSingleQuote || sawDoubleQuote || sawAnsiCQuote
            let wasSingleQuoted = sawSingleQuote && !sawDoubleQuote && !sawAnsiCQuote && !sawUnquoted
            let isPlainUnquotedWord = (pendingRedirectionOp == nil) && !wasQuoted

            if let caseState = caseStack.last {
                switch caseState {
                case .expectingWord:
                    if pendingRedirectionOp != nil {
                        parseFailed = true
                        pendingRedirectionOp = nil
                    }
                    resetTokenState()
                    caseStack[caseStack.count - 1] = .expectingIn
                    return
                case .expectingIn:
                    if isPlainUnquotedWord && currentText == "in" {
                        resetTokenState()
                        emitSilentSubstOrFailureSegment(upTo: i)
                        tokens = []
                        hasUnquotedRedirection = false
                        caseStack[caseStack.count - 1] = .expectingPatternOrEsac
                        segStart = i
                        return
                    } else {
                        parseFailed = true
                        caseStack.removeLast()
                    }
                case .expectingPatternOrEsac:
                    if isPlainUnquotedWord && currentText == "esac" {
                        resetTokenState()
                        caseStack.removeLast()
                        segStart = i
                        return
                    }
                    if pendingRedirectionOp != nil {
                        parseFailed = true
                        pendingRedirectionOp = nil
                    }
                    resetTokenState()
                    caseStack[caseStack.count - 1] = .inPattern
                    return
                case .inPattern:
                    if pendingRedirectionOp != nil {
                        parseFailed = true
                        pendingRedirectionOp = nil
                    }
                    resetTokenState()
                    return
                case .inBody:
                    if isPlainUnquotedWord && currentText == "esac" && tokens.isEmpty {
                        resetTokenState()
                        caseStack.removeLast()
                        segStart = i
                        return
                    }
                }
            }

            if isPlainUnquotedWord && currentText == "case" && isCompoundPrefixOnly(tokens) {
                resetTokenState()
                tokens.removeAll()
                caseStack.append(.expectingWord)
                return
            }

            let kind: ScannedShellToken.Kind
            if let op = pendingRedirectionOp {
                kind = .redirectionTarget(op: op)
                pendingRedirectionOp = nil
            } else {
                kind = .word
            }
            tokens.append(ScannedShellToken(
                text: currentText,
                wasQuoted: wasQuoted,
                wasSingleQuoted: wasSingleQuoted,
                kind: kind
            ))
            resetTokenState()
        }

        func finishSegment(upTo endIndex: Int) {
            flushToken()
            if pendingRedirectionOp != nil {
                parseFailed = true
                pendingRedirectionOp = nil
            }
            let rawSlice = String(chars[segStart..<endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tokens.isEmpty || !commandSubstitutions.isEmpty || hasUnquotedRedirection || hasUnquotedCommandSubst || parseFailed || !rawSlice.isEmpty {
                results.append((
                    raw: rawSlice,
                    segment: ScannedShellSegment(
                        tokens: tokens,
                        commandSubstitutions: commandSubstitutions,
                        hasUnquotedRedirection: hasUnquotedRedirection,
                        hasUnquotedCommandSubst: hasUnquotedCommandSubst,
                        parseFailed: parseFailed
                    )
                ))
            }
            tokens = []
            commandSubstitutions = []
            hasUnquotedRedirection = false
            hasUnquotedCommandSubst = false
            parseFailed = false
        }

        while i < chars.count {
            let ch = chars[i]

            if caseStack.last == .expectingIn && ch == "\n" {
                flushToken()
                i += 1
                continue
            }

            if caseStack.last == .expectingPatternOrEsac || caseStack.last == .inPattern {
                if ch == "\n" {
                    flushToken()
                    i += 1
                    continue
                }
                if ch == "(" && caseStack.last == .expectingPatternOrEsac && !hasTokenStarted && currentText.isEmpty {
                    caseStack[caseStack.count - 1] = .inPattern
                    i += 1
                    continue
                }
                if ch == "|" {
                    flushToken()
                    if caseStack.last == .expectingPatternOrEsac {
                        parseFailed = true
                    }
                    i += 1
                    continue
                }
                if ch == ")" {
                    flushToken()
                    if caseStack.last == .expectingPatternOrEsac {
                        parseFailed = true
                    }
                    emitSilentSubstOrFailureSegment(upTo: i + 1)
                    tokens = []
                    hasUnquotedRedirection = false
                    caseStack[caseStack.count - 1] = .inBody
                    i += 1
                    segStart = i
                    continue
                }
                if ch == ";" || ch == "&" || ch == "<" || ch == ">" {
                    flushToken()
                    parseFailed = true
                    caseStack.removeLast()
                }
            }

            if (caseStack.last == .expectingWord || caseStack.last == .expectingIn)
                && (ch == ";" || ch == "|" || ch == "&" || ch == "(" || ch == ")")
            {
                flushToken()
                if caseStack.last == .expectingWord || caseStack.last == .expectingIn {
                    parseFailed = true
                    caseStack.removeLast()
                }
            }

            // Whitespace terminates current token (newline also terminates segment).
            if ch == "\n" {
                flushToken()
                finishSegment(upTo: i)
                i += 1
                segStart = i
                continue
            }
            if ch.isWhitespace {
                flushToken()
                i += 1
                continue
            }

            // Top-level command separators: `;`, `&&`, `||`, `|`, `&` (when not `&>` / `&>>`)
            if ch == ";" {
                if caseStack.last == .inBody && i + 1 < chars.count && chars[i + 1] == ";" {
                    finishSegment(upTo: i)
                    i += 2
                    segStart = i
                    caseStack[caseStack.count - 1] = .expectingPatternOrEsac
                    continue
                }
                finishSegment(upTo: i)
                i += 1
                segStart = i
                continue
            }
            if ch == "|" {
                let isDouble = (i + 1 < chars.count && chars[i + 1] == "|")
                finishSegment(upTo: i)
                i += isDouble ? 2 : 1
                segStart = i
                continue
            }
            if ch == "&" {
                let next = i + 1 < chars.count ? chars[i + 1] : nil
                if next == ">" {
                    // `&>` or `&>>` redirection
                    flushToken()
                    if pendingRedirectionOp != nil {
                        parseFailed = true
                    }
                    let isAppend = (i + 2 < chars.count && chars[i + 2] == ">")
                    pendingRedirectionOp = isAppend ? "&>>" : "&>"
                    hasUnquotedRedirection = true
                    i += isAppend ? 3 : 2
                    continue
                }
                let isDouble = (next == "&")
                finishSegment(upTo: i)
                i += isDouble ? 2 : 1
                segStart = i
                continue
            }

            // Check fd duplication / fd-prefixed redirection at token boundary:
            // `2>&1`, `1>&2`, `>&2`, `1>&1`, `2>&2`, `2>`, `2>>`, `1>`, `1>>`, `0<`, etc.
            if !hasTokenStarted && currentText.isEmpty {
                if let match = matchFdRedirectionOrDuplication(chars, at: i) {
                    switch match {
                    case let .fdDuplication(text, length):
                        if pendingRedirectionOp != nil {
                            parseFailed = true
                            pendingRedirectionOp = nil
                        }
                        hasUnquotedRedirection = true
                        tokens.append(ScannedShellToken(
                            text: text,
                            wasQuoted: false,
                            wasSingleQuoted: false,
                            kind: .fdDuplication
                        ))
                        i += length
                        continue
                    case let .redirection(op, length):
                        if pendingRedirectionOp != nil {
                            parseFailed = true
                        }
                        pendingRedirectionOp = op
                        hasUnquotedRedirection = true
                        i += length
                        continue
                    }
                }
            }

            // Check `>&N` or `>` / `>>` / `<` / `<<` / `<<<` even right after a word (e.g. `echo hi>/etc/passwd`, `cat</etc/passwd`).
            if ch == ">" || ch == "<" {
                flushToken()
                if let match = matchRedirectionAfterBoundary(chars, at: i) {
                    switch match {
                    case let .fdDuplication(text, length):
                        if pendingRedirectionOp != nil {
                            parseFailed = true
                            pendingRedirectionOp = nil
                        }
                        hasUnquotedRedirection = true
                        tokens.append(ScannedShellToken(
                            text: text,
                            wasQuoted: false,
                            wasSingleQuoted: false,
                            kind: .fdDuplication
                        ))
                        i += length
                        continue
                    case let .redirection(op, length):
                        if pendingRedirectionOp != nil {
                            parseFailed = true
                        }
                        pendingRedirectionOp = op
                        hasUnquotedRedirection = true
                        i += length
                        continue
                    }
                }
            }

            // ANSI-C quote `$'...'`
            if ch == "$", i + 1 < chars.count, chars[i + 1] == "'" {
                hasTokenStarted = true
                sawAnsiCQuote = true
                i += 2
                let (decoded, nextIndex, closed) = scanAnsiCQuoted(chars, startingAt: i)
                currentText.append(decoded)
                i = nextIndex
                if !closed {
                    parseFailed = true
                }
                continue
            }

            // Single quote `'...'`
            if ch == "'" {
                hasTokenStarted = true
                sawSingleQuote = true
                i += 1
                var closed = false
                while i < chars.count {
                    if chars[i] == "'" {
                        closed = true
                        i += 1
                        break
                    }
                    currentText.append(chars[i])
                    i += 1
                }
                if !closed {
                    parseFailed = true
                }
                continue
            }

            // Double quote `"..."`
            if ch == "\"" {
                hasTokenStarted = true
                sawDoubleQuote = true
                i += 1
                let scanRes = scanDoubleQuoted(chars, startingAt: i, depth: depth)
                currentText.append(scanRes.text)
                commandSubstitutions.append(contentsOf: scanRes.substitutions)
                if scanRes.hasCommandSubst {
                    hasUnquotedCommandSubst = true
                }
                if scanRes.parseFailed {
                    parseFailed = true
                }
                i = scanRes.nextIndex
                continue
            }

            // Command substitution `$(...)`
            if ch == "$", i + 1 < chars.count, chars[i + 1] == "(" {
                hasTokenStarted = true
                sawUnquoted = true
                hasUnquotedCommandSubst = true
                let scanRes = scanDollarParenSubst(chars, startingAt: i + 2, depth: depth + 1)
                currentText.append("$(")
                currentText.append(scanRes.body)
                if scanRes.closed {
                    currentText.append(")")
                }
                if !scanRes.body.isEmpty || scanRes.closed {
                    commandSubstitutions.append(scanRes.body)
                }
                if scanRes.parseFailed {
                    parseFailed = true
                }
                i = scanRes.nextIndex
                continue
            }

            // Backtick command substitution `` `...` ``
            if ch == "`" {
                hasTokenStarted = true
                sawUnquoted = true
                hasUnquotedCommandSubst = true
                let scanRes = scanBacktickSubst(chars, startingAt: i + 1, inDoubleQuotes: false, depth: depth + 1)
                currentText.append("`")
                currentText.append(scanRes.body)
                if scanRes.closed {
                    currentText.append("`")
                }
                if !scanRes.body.isEmpty || scanRes.closed {
                    commandSubstitutions.append(scanRes.body)
                }
                if scanRes.parseFailed {
                    parseFailed = true
                }
                i = scanRes.nextIndex
                continue
            }

            // Unquoted backslash escape
            if ch == "\\" {
                hasTokenStarted = true
                sawUnquoted = true
                if i + 1 < chars.count {
                    let next = chars[i + 1]
                    if next == "\n" {
                        // Line continuation
                        i += 2
                        continue
                    }
                    currentText.append(next)
                    i += 2
                } else {
                    // Dangling trailing backslash
                    parseFailed = true
                    i += 1
                }
                continue
            }

            // Plain unquoted character
            hasTokenStarted = true
            sawUnquoted = true
            currentText.append(ch)
            i += 1
        }

        flushToken()
        if !caseStack.isEmpty {
            parseFailed = true
        }
        if segStart < chars.count || hasTokenStarted || !currentText.isEmpty || !tokens.isEmpty || !commandSubstitutions.isEmpty || pendingRedirectionOp != nil || parseFailed {
            finishSegment(upTo: chars.count)
        }

        return results
    }

    // MARK: - Path Candidate Extraction

    /// Extracts conservative path operands (`pathOperands`) and all raw tokens (`allRawTokens`)
    /// from a scanned shell segment.
    static func extractPathCandidates(in segment: ScannedShellSegment) -> (pathOperands: [String], allRawTokens: [String]) {
        let allRawTokens = segment.tokens.map(\.text)
        var pathOperands: [String] = []

        // All redirection targets except exact "/dev/null" are always path operands.
        // `.fdDuplication` tokens (`2>&1`, `1>&2`, `>&2`, `1>&1`, `2>&2`) are never paths.
        for token in segment.tokens {
            if case .redirectionTarget = token.kind, token.text != "/dev/null" {
                let normalized = normalizeUnquotedTokenText(token)
                if !normalized.isEmpty {
                    pathOperands.append(normalized)
                }
            }
        }

        let wordTokens = normalizeGroupingTokens(in: segment.tokens.filter { $0.kind == .word })
        guard !wordTokens.isEmpty else {
            return (pathOperands, allRawTokens)
        }

        var unwrappedPathOperands: [String] = []
        guard let idx = unwrapPrefixesAndWrappers(in: wordTokens, pathOperands: &unwrappedPathOperands) else {
            pathOperands.append(contentsOf: unwrappedPathOperands)
            return (pathOperands, allRawTokens)
        }
        pathOperands.append(contentsOf: unwrappedPathOperands)

        let cmdToken = wordTokens[idx].text
        let cmdName = URL(fileURLWithPath: cmdToken).lastPathComponent.lowercased()
        let args = Array(wordTokens[(idx + 1)...])

        switch cmdName {
        case "grep", "egrep", "fgrep":
            extractGrepOrRgPaths(args: args, isRg: false, into: &pathOperands)
        case "rg":
            extractGrepOrRgPaths(args: args, isRg: true, into: &pathOperands)
        case "sed":
            extractSedPaths(args: args, into: &pathOperands)
        case "awk":
            extractAwkPaths(args: args, into: &pathOperands)
        case "jq":
            extractJqPaths(args: args, into: &pathOperands)
        case "cut":
            extractCutPaths(args: args, into: &pathOperands)
        case "tr":
            // All operands (`SET1`, `SET2`) are non-path.
            break
        case "curl":
            extractCurlPaths(args: args, into: &pathOperands)
        case "echo", "printf":
            // Format/text operands are non-path.
            break
        default:
            extractFailClosedPaths(args: args, into: &pathOperands)
        }

        return (pathOperands, allRawTokens)
    }

    // MARK: - Unwrapped Command Extraction (for Policy Evaluation)

    /// Returns the unwrapped command token and argument word list after stripping leading
    /// `VAR=VAL` assignments and `command`/`timeout`/`xargs` wrappers.
    static func unwrappedCommandWords(in segment: ScannedShellSegment) -> [String] {
        unwrappedCommandTokens(in: segment).map(\.text)
    }

    /// Returns the unwrapped command word list along with whether an `xargs` wrapper was traversed.
    static func unwrappedCommandWordsWithXargsFlag(in segment: ScannedShellSegment) -> (words: [String], fromXargs: Bool) {
        let wordTokens = normalizeGroupingTokens(in: segment.tokens.filter { $0.kind == .word })
        var ignoredPaths: [String] = []
        var fromXargs = false
        guard let idx = unwrapPrefixesAndWrappers(
            in: wordTokens,
            pathOperands: &ignoredPaths,
            fromXargs: &fromXargs
        ) else {
            return ([], fromXargs)
        }
        return (Array(wordTokens[idx...]).map(\.text), fromXargs)
    }

    /// Returns the unwrapped command and argument `ScannedShellToken`s after stripping leading
    /// grouping tokens, `VAR=VAL` assignments, and `command`/`timeout`/`xargs`/`env`/`time`/`nohup`/`nice` wrappers.
    static func unwrappedCommandTokens(in segment: ScannedShellSegment) -> [ScannedShellToken] {
        let wordTokens = normalizeGroupingTokens(in: segment.tokens.filter { $0.kind == .word })
        var ignoredPaths: [String] = []
        var ignoredXargs = false
        guard let idx = unwrapPrefixesAndWrappers(
            in: wordTokens,
            pathOperands: &ignoredPaths,
            fromXargs: &ignoredXargs
        ) else {
            return []
        }
        return Array(wordTokens[idx...])
    }

    static func normalizeUnquotedTokenText(_ token: ScannedShellToken) -> String {
        guard !token.wasQuoted else { return token.text }
        var text = token.text
        while let first = text.first, first == "(" || first == "{" {
            text.removeFirst()
        }
        while let last = text.last {
            if last == "}" {
                text.removeLast()
            } else if last == ")" && parenBalance(text) < 0 {
                text.removeLast()
            } else {
                break
            }
        }
        return text
    }

    private static func parenBalance(_ s: String) -> Int {
        var bal = 0
        for ch in s {
            if ch == "(" { bal += 1 }
            else if ch == ")" { bal -= 1 }
        }
        return bal
    }

    private static func normalizeGroupingTokens(in wordTokens: [ScannedShellToken]) -> [ScannedShellToken] {
        var out: [ScannedShellToken] = []
        out.reserveCapacity(wordTokens.count)
        for token in wordTokens {
            let trimmed = normalizeUnquotedTokenText(token)
            if trimmed.isEmpty && !token.wasQuoted {
                continue
            }
            if trimmed == token.text {
                out.append(token)
            } else {
                out.append(ScannedShellToken(
                    text: trimmed,
                    wasQuoted: token.wasQuoted,
                    wasSingleQuoted: token.wasSingleQuoted,
                    kind: token.kind
                ))
            }
        }
        return out
    }

    /// Unwraps leading grouping/compound tokens, `VAR=VAL` assignments, and
    /// `command`/`timeout`/`xargs`/`env`/`time`/`nohup`/`nice` wrappers,
    /// appending any discovered wrapper/assignment/binary path operands to `pathOperands`.
    /// Returns the index of the wrapped command token in `wordTokens`, or `nil` if no
    /// wrapped command is executed (e.g., assignment-only or `command -v`).
    private static func unwrapPrefixesAndWrappers(
        in wordTokens: [ScannedShellToken],
        pathOperands: inout [String]
    ) -> Int? {
        var ignoredXargs = false
        return unwrapPrefixesAndWrappers(in: wordTokens, pathOperands: &pathOperands, fromXargs: &ignoredXargs)
    }

    private static func unwrapPrefixesAndWrappers(
        in wordTokens: [ScannedShellToken],
        pathOperands: inout [String],
        fromXargs: inout Bool
    ) -> Int? {
        var idx = 0
        let compoundPrefixKeywords: Set<String> = ["{", "(", "!", "then", "do", "else", "elif"]

        unwrapLoop: while idx < wordTokens.count {
            let token = wordTokens[idx]

            // Leading shell grouping / compound control-flow prefix tokens
            if !token.wasQuoted && compoundPrefixKeywords.contains(token.text) {
                idx += 1
                continue unwrapLoop
            }

            // Leading `VAR=VAL` assignment
            if !token.wasSingleQuoted, let eqIdx = token.text.firstIndex(of: "=") {
                let key = String(token.text[..<eqIdx])
                if isValidShellIdentifier(key) {
                    let val = String(token.text[token.text.index(after: eqIdx)...])
                    if !val.isEmpty {
                        pathOperands.append(val)
                    }
                    idx += 1
                    continue unwrapLoop
                }
            }

            // Include `argv[0]` whenever it contains `/` (e.g., `/usr/local/bin/varbor`, `../evil`).
            if token.text.contains("/") {
                pathOperands.append(token.text)
            }

            let cmdBase = URL(fileURLWithPath: token.text).lastPathComponent.lowercased()

            switch cmdBase {
            case "env":
                idx += 1
                while idx < wordTokens.count {
                    let arg = wordTokens[idx].text
                    if arg == "--" {
                        idx += 1
                        break
                    }
                    if arg == "-u" || arg == "--unset" || arg == "-S" || arg == "--split-string" {
                        idx += 2
                        continue
                    }
                    if arg == "-C" || arg == "--chdir" {
                        idx += 1
                        if idx < wordTokens.count {
                            pathOperands.append(wordTokens[idx].text)
                            idx += 1
                        }
                        continue
                    }
                    if arg.hasPrefix("--chdir=") {
                        let val = String(arg.dropFirst("--chdir=".count))
                        if !val.isEmpty {
                            pathOperands.append(val)
                        }
                        idx += 1
                        continue
                    }
                    if arg.hasPrefix("-") && arg.count > 1 {
                        idx += 1
                        continue
                    }
                    break
                }
                continue unwrapLoop

            case "time":
                idx += 1
                while idx < wordTokens.count {
                    let arg = wordTokens[idx].text
                    if arg == "--" {
                        idx += 1
                        break
                    }
                    if arg == "-p" || arg == "--portability" {
                        idx += 1
                        continue
                    }
                    break
                }
                continue unwrapLoop

            case "nohup":
                idx += 1
                if idx < wordTokens.count && wordTokens[idx].text == "--" {
                    idx += 1
                }
                continue unwrapLoop

            case "nice":
                idx += 1
                while idx < wordTokens.count {
                    let arg = wordTokens[idx].text
                    if arg == "--" {
                        idx += 1
                        break
                    }
                    if arg == "-n" || arg == "--adjustment" {
                        idx += 2
                        continue
                    }
                    if arg.hasPrefix("--adjustment=")
                        || (arg.hasPrefix("-n") && arg.count > 2)
                        || (arg.hasPrefix("-") && arg.count > 1 && arg.dropFirst().allSatisfy(\.isNumber))
                    {
                        idx += 1
                        continue
                    }
                    break
                }
                continue unwrapLoop

            case "command":
                idx += 1
                var queryOnly = false
                while idx < wordTokens.count {
                    let arg = wordTokens[idx].text
                    if arg == "--" {
                        idx += 1
                        break
                    }
                    if arg == "-p" {
                        idx += 1
                        continue
                    }
                    if arg == "-v" || arg == "-V" || arg == "-pv" || arg == "-pV" || arg == "-vp" || arg == "-Vp" {
                        queryOnly = true
                        idx += 1
                        continue
                    }
                    break
                }
                if queryOnly {
                    // Remaining args are lookup names, not an executed wrapped command; fail-closed on non-flag operands.
                    while idx < wordTokens.count {
                        let arg = wordTokens[idx].text
                        if !arg.hasPrefix("-") {
                            pathOperands.append(arg)
                        }
                        idx += 1
                    }
                    return nil
                }
                continue unwrapLoop

            case "timeout":
                idx += 1
                var sawEndOfFlags = false
                while idx < wordTokens.count {
                    let arg = wordTokens[idx].text
                    if arg == "--" {
                        sawEndOfFlags = true
                        idx += 1
                        break
                    }
                    if arg == "--preserve-status" || arg == "--foreground" || arg == "-v" || arg == "--verbose" {
                        idx += 1
                        continue
                    }
                    if arg == "-k" || arg == "--kill-after" || arg == "-s" || arg == "--signal" {
                        idx += 2
                        continue
                    }
                    if arg.hasPrefix("--kill-after=") || arg.hasPrefix("--signal=") || arg.hasPrefix("-k") || arg.hasPrefix("-s") {
                        idx += 1
                        continue
                    }
                    if arg.hasPrefix("-") && arg.count > 1 {
                        idx += 1
                        continue
                    }
                    // 1st positional is duration (e.g., `5`, `10s`)
                    idx += 1
                    break
                }
                if sawEndOfFlags && idx < wordTokens.count {
                    idx += 1
                }
                continue unwrapLoop

            case "xargs":
                fromXargs = true
                idx += 1
                let valueFlagsLong: Set<String> = [
                    "--max-args", "--max-lines", "--replace", "--delimiter",
                    "--max-procs", "--max-chars", "--eof",
                ]
                let pathFlagsLong: Set<String> = ["--arg-file"]
                let valueShortChars: Set<Character> = ["n", "L", "l", "I", "i", "d", "P", "s", "E", "e", "J"]
                let pathShortChars: Set<Character> = ["a"]

                while idx < wordTokens.count {
                    let arg = wordTokens[idx].text
                    if arg == "--" {
                        idx += 1
                        break
                    }
                    if arg.hasPrefix("--") {
                        if let eqIdx = arg.firstIndex(of: "=") {
                            let flag = String(arg[..<eqIdx])
                            let val = String(arg[arg.index(after: eqIdx)...])
                            if pathFlagsLong.contains(flag) && !val.isEmpty {
                                pathOperands.append(val)
                            }
                            idx += 1
                            continue
                        }
                        if pathFlagsLong.contains(arg) {
                            idx += 1
                            if idx < wordTokens.count {
                                pathOperands.append(wordTokens[idx].text)
                                idx += 1
                            }
                            continue
                        }
                        if valueFlagsLong.contains(arg) {
                            idx += 2
                            continue
                        }
                        idx += 1
                        continue
                    }
                    if arg.hasPrefix("-") && arg.count > 1 {
                        let chars = Array(arg.dropFirst())
                        var ci = 0
                        var advanceNext = false
                        var nextIsPath = false
                        while ci < chars.count {
                            let c = chars[ci]
                            let rest = ci + 1 < chars.count ? String(chars[(ci + 1)...]) : nil
                            if pathShortChars.contains(c) {
                                if let rest, !rest.isEmpty {
                                    pathOperands.append(rest)
                                } else {
                                    advanceNext = true
                                    nextIsPath = true
                                }
                                break
                            }
                            if valueShortChars.contains(c) {
                                if rest == nil || rest?.isEmpty == true {
                                    advanceNext = true
                                }
                                break
                            }
                            ci += 1
                        }
                        idx += 1
                        if advanceNext && idx < wordTokens.count {
                            if nextIsPath {
                                pathOperands.append(wordTokens[idx].text)
                            }
                            idx += 1
                        }
                        continue
                    }
                    break
                }
                continue unwrapLoop

            default:
                break unwrapLoop
            }
        }

        return idx < wordTokens.count ? idx : nil
    }

    // MARK: - Per-Command Path Extractors

    private static func extractGrepOrRgPaths(
        args: [ScannedShellToken],
        isRg: Bool,
        into pathOperands: inout [String]
    ) {
        let nonPathValueLongFlags: Set<String> = isRg
            ? [
                "--regexp", "--glob", "--type", "--type-not", "--max-count",
                "--after-context", "--before-context", "--context", "--threads",
                "--max-depth", "--max-filesize", "--color", "--colour", "--engine",
                "--replace", "--sort", "--sortr", "--type-add",
            ]
            : [
                "--regexp", "--after-context", "--before-context", "--context",
                "--max-count", "--include", "--exclude", "--exclude-dir",
                "--color", "--colour", "--label", "--binary-files",
            ]
        let pathValueLongFlags: Set<String> = isRg
            ? ["--file", "--ignore-file"]
            : ["--file"]
        let nonPathShortChars: Set<Character> = isRg
            ? ["e", "g", "t", "T", "m", "A", "B", "C", "j", "r"]
            : ["e", "A", "B", "C", "m"]
        let pathShortChars: Set<Character> = ["f"]

        var hasExplicitPattern = false
        var seenPatternPositional = false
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
                    if flag == "--regexp" {
                        hasExplicitPattern = true
                    } else if pathValueLongFlags.contains(flag) {
                        if flag == "--file" { hasExplicitPattern = true }
                        if !val.isEmpty { pathOperands.append(val) }
                    } else if !nonPathValueLongFlags.contains(flag), !val.isEmpty {
                        pathOperands.append(val)
                    }
                    i += 1
                    continue
                }
                if isRg && arg == "--files" {
                    hasExplicitPattern = true
                    i += 1
                    continue
                }
                if arg == "--regexp" {
                    hasExplicitPattern = true
                    i += 2
                    continue
                }
                if pathValueLongFlags.contains(arg) {
                    if arg == "--file" { hasExplicitPattern = true }
                    i += 1
                    if i < args.count {
                        pathOperands.append(args[i].text)
                        i += 1
                    }
                    continue
                }
                if nonPathValueLongFlags.contains(arg) {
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
                    if pathShortChars.contains(c) {
                        hasExplicitPattern = true
                        if let rest, !rest.isEmpty {
                            pathOperands.append(rest)
                        } else {
                            consumedNext = true
                            if i + 1 < args.count {
                                pathOperands.append(args[i + 1].text)
                            }
                        }
                        break
                    }
                    if nonPathShortChars.contains(c) {
                        if c == "e" { hasExplicitPattern = true }
                        if rest == nil || rest?.isEmpty == true {
                            consumedNext = true
                        }
                        break
                    }
                }
                i += consumedNext ? 2 : 1
                continue
            }

            // Positional operand
            if !hasExplicitPattern && !seenPatternPositional {
                seenPatternPositional = true
            } else {
                pathOperands.append(arg)
            }
            i += 1
        }
    }

    private static func extractSedPaths(
        args: [ScannedShellToken],
        into pathOperands: inout [String]
    ) {
        var hasExplicitScript = false
        var seenScriptPositional = false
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
                    if flag == "--expression" {
                        hasExplicitScript = true
                    } else if flag == "--file" {
                        hasExplicitScript = true
                        if !val.isEmpty { pathOperands.append(val) }
                    } else if flag != "--in-place", !val.isEmpty {
                        pathOperands.append(val)
                    }
                    i += 1
                    continue
                }
                if arg == "--expression" {
                    hasExplicitScript = true
                    i += 2
                    continue
                }
                if arg == "--file" {
                    hasExplicitScript = true
                    i += 1
                    if i < args.count {
                        pathOperands.append(args[i].text)
                        i += 1
                    }
                    continue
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
                        if rest == nil || rest?.isEmpty == true {
                            consumedNext = true
                        }
                        break
                    }
                    if c == "f" {
                        hasExplicitScript = true
                        if let rest, !rest.isEmpty {
                            pathOperands.append(rest)
                        } else {
                            consumedNext = true
                            if i + 1 < args.count {
                                pathOperands.append(args[i + 1].text)
                            }
                        }
                        break
                    }
                    if c == "i" {
                        if rest == nil || rest?.isEmpty == true {
                            sawStandaloneI = true
                        }
                        // Attached `-i<ext>` consumes rest as non-path backup suffix.
                        break
                    }
                }
                i += consumedNext ? 2 : 1
                // Handle BSD `sed -i '' 's/a/b/' file` without misclassifying `-i '/beta/p' /etc/passwd`.
                if sawStandaloneI, i < args.count, args[i].text.isEmpty, args[i].wasQuoted {
                    i += 1
                }
                continue
            }

            if !hasExplicitScript && !seenScriptPositional {
                seenScriptPositional = true
            } else {
                pathOperands.append(arg)
            }
            i += 1
        }
    }

    private static func extractAwkPaths(
        args: [ScannedShellToken],
        into pathOperands: inout [String]
    ) {
        var hasExplicitProgram = false
        var seenProgramPositional = false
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
                    if flag == "--file" {
                        hasExplicitProgram = true
                        if !val.isEmpty { pathOperands.append(val) }
                    } else if flag != "--field-separator" && flag != "--assign", !val.isEmpty {
                        pathOperands.append(val)
                    }
                    i += 1
                    continue
                }
                if arg == "--file" {
                    hasExplicitProgram = true
                    i += 1
                    if i < args.count {
                        pathOperands.append(args[i].text)
                        i += 1
                    }
                    continue
                }
                if arg == "--field-separator" || arg == "--assign" {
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
                    if c == "f" {
                        hasExplicitProgram = true
                        if let rest, !rest.isEmpty {
                            pathOperands.append(rest)
                        } else {
                            consumedNext = true
                            if i + 1 < args.count {
                                pathOperands.append(args[i + 1].text)
                            }
                        }
                        break
                    }
                    if c == "F" || c == "v" {
                        if rest == nil || rest?.isEmpty == true {
                            consumedNext = true
                        }
                        break
                    }
                }
                i += consumedNext ? 2 : 1
                continue
            }

            if !hasExplicitProgram && !seenProgramPositional {
                seenProgramPositional = true
            } else {
                pathOperands.append(arg)
            }
            i += 1
        }
    }

    private static func extractJqPaths(
        args: [ScannedShellToken],
        into pathOperands: inout [String]
    ) {
        var hasExplicitFilter = false
        var seenFilterPositional = false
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
                    if flag == "--from-file" {
                        hasExplicitFilter = true
                        if !val.isEmpty { pathOperands.append(val) }
                    } else if !val.isEmpty {
                        pathOperands.append(val)
                    }
                    i += 1
                    continue
                }
                if arg == "--arg" || arg == "--argjson" {
                    // Takes `<key> <val>` — neither is a file path.
                    i += 3
                    continue
                }
                if arg == "--from-file" {
                    hasExplicitFilter = true
                    i += 1
                    if i < args.count {
                        pathOperands.append(args[i].text)
                        i += 1
                    }
                    continue
                }
                if arg == "--slurpfile" || arg == "--rawfile" {
                    // `<var> <file>` — skip `<var>`, record `<file>`.
                    if i + 2 < args.count {
                        pathOperands.append(args[i + 2].text)
                    }
                    i += 3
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
                    if c == "f" {
                        hasExplicitFilter = true
                        if let rest, !rest.isEmpty {
                            pathOperands.append(rest)
                        } else {
                            consumedNext = true
                            if i + 1 < args.count {
                                pathOperands.append(args[i + 1].text)
                            }
                        }
                        break
                    }
                    if c == "L" {
                        if let rest, !rest.isEmpty {
                            pathOperands.append(rest)
                        } else {
                            consumedNext = true
                            if i + 1 < args.count {
                                pathOperands.append(args[i + 1].text)
                            }
                        }
                        break
                    }
                }
                i += consumedNext ? 2 : 1
                continue
            }

            if !hasExplicitFilter && !seenFilterPositional {
                seenFilterPositional = true
            } else {
                pathOperands.append(arg)
            }
            i += 1
        }
    }

    private static func extractCutPaths(
        args: [ScannedShellToken],
        into pathOperands: inout [String]
    ) {
        let nonPathLongFlags: Set<String> = ["--delimiter", "--fields", "--characters", "--bytes", "--output-delimiter"]
        let nonPathShortChars: Set<Character> = ["d", "f", "c", "b"]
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
                    if !nonPathLongFlags.contains(flag), !val.isEmpty {
                        pathOperands.append(val)
                    }
                    i += 1
                    continue
                }
                if nonPathLongFlags.contains(arg) {
                    i += 2
                    continue
                }
                i += 1
                continue
            }
            if !endOfFlags && arg.hasPrefix("-") && arg.count > 1 {
                let chars = Array(arg.dropFirst())
                var consumedNext = false
                for (ci, c) in chars.enumerated() where nonPathShortChars.contains(c) {
                    let rest = ci + 1 < chars.count ? String(chars[(ci + 1)...]) : nil
                    if rest == nil || rest?.isEmpty == true {
                        consumedNext = true
                    }
                    break
                }
                i += consumedNext ? 2 : 1
                continue
            }
            pathOperands.append(arg)
            i += 1
        }
    }

    private static func extractCurlPaths(
        args: [ScannedShellToken],
        into pathOperands: inout [String]
    ) {
        let pathValueLongFlags: Set<String> = [
            "--output", "--config", "--upload-file", "--dump-header",
            "--netrc-file", "--unix-socket", "--libcurl", "--url",
        ]
        let nonPathValueLongFlags: Set<String> = [
            "--header", "--data", "--data-raw", "--data-binary", "--data-urlencode",
            "--write-out", "--user-agent", "--user", "--request",
            "--connect-timeout", "--max-time",
        ]
        let pathShortChars: Set<Character> = ["o", "K", "T", "D"]
        let nonPathShortChars: Set<Character> = ["H", "d", "w", "A", "u", "X", "m"]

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
                    if pathValueLongFlags.contains(flag) {
                        if !(flag == "--output" && val == "/dev/null"), !val.isEmpty {
                            pathOperands.append(val)
                        }
                    } else if !nonPathValueLongFlags.contains(flag), !val.isEmpty {
                        pathOperands.append(val)
                    }
                    i += 1
                    continue
                }
                if pathValueLongFlags.contains(arg) {
                    i += 1
                    if i < args.count {
                        let val = args[i].text
                        if !(arg == "--output" && val == "/dev/null") {
                            pathOperands.append(val)
                        }
                        i += 1
                    }
                    continue
                }
                if nonPathValueLongFlags.contains(arg) {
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
                    if pathShortChars.contains(c) {
                        let val: String?
                        if let rest, !rest.isEmpty {
                            val = rest
                        } else {
                            consumedNext = true
                            val = i + 1 < args.count ? args[i + 1].text : nil
                        }
                        if let val, !(c == "o" && val == "/dev/null") {
                            pathOperands.append(val)
                        }
                        break
                    }
                    if nonPathShortChars.contains(c) {
                        if rest == nil || rest?.isEmpty == true {
                            consumedNext = true
                        }
                        break
                    }
                }
                i += consumedNext ? 2 : 1
                continue
            }
            pathOperands.append(arg)
            i += 1
        }
    }

    private static func extractFailClosedPaths(
        args: [ScannedShellToken],
        into pathOperands: inout [String]
    ) {
        var endOfFlags = false
        for token in args {
            let arg = token.text
            if !endOfFlags && arg == "--" {
                endOfFlags = true
                continue
            }
            if !endOfFlags && arg.hasPrefix("-") {
                if let eqIdx = arg.firstIndex(of: "=") {
                    let rhs = String(arg[arg.index(after: eqIdx)...])
                    if !rhs.isEmpty {
                        pathOperands.append(rhs)
                    }
                } else if arg.contains("/") {
                    pathOperands.append(arg)
                }
                continue
            }
            pathOperands.append(arg)
        }
    }

    // MARK: - Fallback Raw Splitter (for parseFailed)

    static func rawFallbackSplit(_ commandLine: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for ch in commandLine {
            if ch.isWhitespace || ch == ";" || ch == "|" || ch == "&" || ch == "<" || ch == ">" || ch == "'" || ch == "\"" || ch == "`" || ch == "(" || ch == ")" {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    // MARK: - Lexer Helpers

    private enum RedirectionMatch {
        case fdDuplication(text: String, length: Int)
        case redirection(op: String, length: Int)
    }

    private static func matchFdRedirectionOrDuplication(_ chars: [Character], at index: Int) -> RedirectionMatch? {
        // `[0-9]+>&[0-9]+` (e.g. `2>&1`, `1>&2`, `1>&1`, `2>&2`)
        var digitEnd = index
        while digitEnd < chars.count && chars[digitEnd].isASCII && chars[digitEnd].isNumber {
            digitEnd += 1
        }
        if digitEnd > index && digitEnd < chars.count {
            let opChar = chars[digitEnd]
            if opChar == ">" || opChar == "<" {
                if let after = matchRedirectionAfterBoundary(chars, at: digitEnd, fdPrefix: String(chars[index..<digitEnd])) {
                    switch after {
                    case let .fdDuplication(text, len):
                        return .fdDuplication(text: text, length: (digitEnd - index) + len)
                    case let .redirection(op, len):
                        return .redirection(op: op, length: (digitEnd - index) + len)
                    }
                }
            }
        }
        if chars[index] == ">" || chars[index] == "<" {
            return matchRedirectionAfterBoundary(chars, at: index)
        }
        return nil
    }

    private static func matchRedirectionAfterBoundary(
        _ chars: [Character],
        at index: Int,
        fdPrefix: String = ""
    ) -> RedirectionMatch? {
        let ch = chars[index]
        guard ch == ">" || ch == "<" else { return nil }

        if ch == ">" {
            if index + 1 < chars.count && chars[index + 1] == ">" {
                return .redirection(op: fdPrefix + ">>", length: 2)
            }
            if index + 1 < chars.count && chars[index + 1] == "&" {
                // Check if `>&N` (fd duplication like `>&2`, `2>&1`, `1>&2`, `1>&1`, `2>&2`)
                var d = index + 2
                while d < chars.count && chars[d].isASCII && chars[d].isNumber {
                    d += 1
                }
                if d > index + 2 && (d == chars.count || chars[d].isWhitespace || chars[d] == ";" || chars[d] == "|" || chars[d] == "&" || chars[d] == ">" || chars[d] == "<") {
                    let dupText = fdPrefix + String(chars[index..<d])
                    return .fdDuplication(text: dupText, length: d - index)
                }
                return .redirection(op: fdPrefix + ">&", length: 2)
            }
            return .redirection(op: fdPrefix + ">", length: 1)
        }

        // ch == "<"
        if index + 2 < chars.count && chars[index + 1] == "<" && chars[index + 2] == "<" {
            return .redirection(op: fdPrefix + "<<<", length: 3)
        }
        if index + 1 < chars.count && chars[index + 1] == "<" {
            return .redirection(op: fdPrefix + "<<", length: 2)
        }
        if index + 1 < chars.count && chars[index + 1] == "&" {
            var d = index + 2
            while d < chars.count && chars[d].isASCII && chars[d].isNumber {
                d += 1
            }
            if d > index + 2 && (d == chars.count || chars[d].isWhitespace || chars[d] == ";" || chars[d] == "|" || chars[d] == "&") {
                let dupText = fdPrefix + String(chars[index..<d])
                return .fdDuplication(text: dupText, length: d - index)
            }
        }
        return .redirection(op: fdPrefix + "<", length: 1)
    }

    private struct DoubleQuoteScanResult {
        let text: String
        let nextIndex: Int
        let substitutions: [String]
        let hasCommandSubst: Bool
        let parseFailed: Bool
    }

    private static func scanDoubleQuoted(
        _ chars: [Character],
        startingAt start: Int,
        depth: Int
    ) -> DoubleQuoteScanResult {
        var i = start
        var text = ""
        var substitutions: [String] = []
        var hasCommandSubst = false
        var parseFailed = false

        while i < chars.count {
            let ch = chars[i]
            if ch == "\"" {
                return DoubleQuoteScanResult(
                    text: text,
                    nextIndex: i + 1,
                    substitutions: substitutions,
                    hasCommandSubst: hasCommandSubst,
                    parseFailed: parseFailed
                )
            }
            if ch == "\\" && i + 1 < chars.count {
                let next = chars[i + 1]
                if next == "\"" || next == "\\" || next == "$" || next == "`" {
                    text.append(next)
                    i += 2
                    continue
                }
                if next == "\n" {
                    i += 2
                    continue
                }
                text.append(ch)
                text.append(next)
                i += 2
                continue
            }
            if ch == "$", i + 1 < chars.count, chars[i + 1] == "(" {
                hasCommandSubst = true
                let sub = scanDollarParenSubst(chars, startingAt: i + 2, depth: depth + 1)
                text.append("$(")
                text.append(sub.body)
                if sub.closed { text.append(")") }
                if !sub.body.isEmpty || sub.closed {
                    substitutions.append(sub.body)
                }
                if sub.parseFailed { parseFailed = true }
                i = sub.nextIndex
                continue
            }
            if ch == "`" {
                hasCommandSubst = true
                let sub = scanBacktickSubst(chars, startingAt: i + 1, inDoubleQuotes: true, depth: depth + 1)
                text.append("`")
                text.append(sub.body)
                if sub.closed { text.append("`") }
                if !sub.body.isEmpty || sub.closed {
                    substitutions.append(sub.body)
                }
                if sub.parseFailed { parseFailed = true }
                i = sub.nextIndex
                continue
            }
            text.append(ch)
            i += 1
        }

        return DoubleQuoteScanResult(
            text: text,
            nextIndex: i,
            substitutions: substitutions,
            hasCommandSubst: hasCommandSubst,
            parseFailed: true
        )
    }

    private struct SubstScanResult {
        let body: String
        let nextIndex: Int
        let closed: Bool
        let parseFailed: Bool
    }

    private static func scanDollarParenSubst(
        _ chars: [Character],
        startingAt start: Int,
        depth: Int
    ) -> SubstScanResult {
        if depth > maxRecursionDepth {
            // Still consume up to matching `)` if possible, or EOF, and fail-closed.
            var i = start
            var parenDepth = 1
            while i < chars.count && parenDepth > 0 {
                if chars[i] == "(" { parenDepth += 1 }
                else if chars[i] == ")" { parenDepth -= 1 }
                i += 1
            }
            return SubstScanResult(
                body: String(chars[start..<max(start, i - (parenDepth == 0 ? 1 : 0))]),
                nextIndex: i,
                closed: parenDepth == 0,
                parseFailed: true
            )
        }

        var i = start
        var body = ""
        var parenDepth = 1
        var parseFailed = false

        while i < chars.count {
            let ch = chars[i]
            if ch == ")" {
                parenDepth -= 1
                if parenDepth == 0 {
                    return SubstScanResult(body: body, nextIndex: i + 1, closed: true, parseFailed: parseFailed)
                }
                body.append(ch)
                i += 1
                continue
            }
            if ch == "(" {
                parenDepth += 1
                body.append(ch)
                i += 1
                continue
            }
            if ch == "$" && i + 1 < chars.count && chars[i + 1] == "'" {
                body.append("$'")
                i += 2
                var closed = false
                while i < chars.count {
                    let c = chars[i]
                    body.append(c)
                    i += 1
                    if c == "\\" && i < chars.count {
                        body.append(chars[i])
                        i += 1
                    } else if c == "'" {
                        closed = true
                        break
                    }
                }
                if !closed { parseFailed = true }
                continue
            }
            if ch == "'" {
                body.append(ch)
                i += 1
                var closed = false
                while i < chars.count {
                    let c = chars[i]
                    body.append(c)
                    i += 1
                    if c == "'" {
                        closed = true
                        break
                    }
                }
                if !closed { parseFailed = true }
                continue
            }
            if ch == "$" && i + 1 < chars.count && chars[i + 1] == "(" {
                let nested = scanDollarParenSubst(chars, startingAt: i + 2, depth: depth + 1)
                body.append("$(")
                body.append(nested.body)
                if nested.closed { body.append(")") }
                if nested.parseFailed { parseFailed = true }
                i = nested.nextIndex
                continue
            }
            if ch == "\"" {
                let quoteStart = i
                let dq = scanDoubleQuoted(chars, startingAt: i + 1, depth: depth)
                body.append(contentsOf: chars[quoteStart..<dq.nextIndex])
                if dq.parseFailed { parseFailed = true }
                i = dq.nextIndex
                continue
            }
            if ch == "`" {
                let sub = scanBacktickSubst(chars, startingAt: i + 1, inDoubleQuotes: false, depth: depth + 1)
                body.append("`")
                body.append(sub.body)
                if sub.closed { body.append("`") }
                if sub.parseFailed { parseFailed = true }
                i = sub.nextIndex
                continue
            }
            if ch == "\\" && i + 1 < chars.count {
                body.append(ch)
                body.append(chars[i + 1])
                i += 2
                continue
            }
            body.append(ch)
            i += 1
        }

        return SubstScanResult(body: body, nextIndex: i, closed: false, parseFailed: true)
    }

    private static func scanBacktickSubst(
        _ chars: [Character],
        startingAt start: Int,
        inDoubleQuotes: Bool,
        depth: Int
    ) -> SubstScanResult {
        if depth > maxRecursionDepth {
            var i = start
            while i < chars.count && chars[i] != "`" {
                if chars[i] == "\\" && i + 1 < chars.count { i += 2 }
                else { i += 1 }
            }
            let endIdx = i
            if i < chars.count && chars[i] == "`" { i += 1 }
            return SubstScanResult(
                body: String(chars[start..<endIdx]),
                nextIndex: i,
                closed: endIdx < chars.count,
                parseFailed: true
            )
        }

        var i = start
        var body = ""
        var parseFailed = false

        while i < chars.count {
            let ch = chars[i]
            if ch == "`" {
                return SubstScanResult(body: body, nextIndex: i + 1, closed: true, parseFailed: parseFailed)
            }
            if ch == "\\" && i + 1 < chars.count {
                let next = chars[i + 1]
                if next == "\\" || next == "`" || next == "$" || (inDoubleQuotes && next == "\"") {
                    body.append(next)
                    i += 2
                    continue
                }
                body.append(ch)
                body.append(next)
                i += 2
                continue
            }
            if ch == "'" {
                body.append(ch)
                i += 1
                var closed = false
                while i < chars.count {
                    let c = chars[i]
                    body.append(c)
                    i += 1
                    if c == "'" {
                        closed = true
                        break
                    }
                }
                if !closed { parseFailed = true }
                continue
            }
            if ch == "$" && i + 1 < chars.count && chars[i + 1] == "(" {
                let nested = scanDollarParenSubst(chars, startingAt: i + 2, depth: depth + 1)
                body.append("$(")
                body.append(nested.body)
                if nested.closed { body.append(")") }
                if nested.parseFailed { parseFailed = true }
                i = nested.nextIndex
                continue
            }
            if ch == "\"" {
                let quoteStart = i
                let dq = scanDoubleQuoted(chars, startingAt: i + 1, depth: depth)
                body.append(contentsOf: chars[quoteStart..<dq.nextIndex])
                if dq.parseFailed { parseFailed = true }
                i = dq.nextIndex
                continue
            }
            body.append(ch)
            i += 1
        }

        return SubstScanResult(body: body, nextIndex: i, closed: false, parseFailed: true)
    }

    private static func scanAnsiCQuoted(
        _ chars: [Character],
        startingAt start: Int
    ) -> (decoded: String, nextIndex: Int, closed: Bool) {
        var i = start
        var out = ""

        while i < chars.count {
            let ch = chars[i]
            if ch == "'" {
                return (out, i + 1, true)
            }
            if ch == "\\" && i + 1 < chars.count {
                let next = chars[i + 1]
                switch next {
                case "n": out.append("\n"); i += 2
                case "t": out.append("\t"); i += 2
                case "r": out.append("\r"); i += 2
                case "a": out.append("\u{07}"); i += 2
                case "b": out.append("\u{08}"); i += 2
                case "e", "E": out.append("\u{1B}"); i += 2
                case "f": out.append("\u{0C}"); i += 2
                case "v": out.append("\u{0B}"); i += 2
                case "\\": out.append("\\"); i += 2
                case "'": out.append("'"); i += 2
                case "\"": out.append("\""); i += 2
                case "x":
                    var hex = ""
                    var j = i + 2
                    while j < chars.count && hex.count < 2 && chars[j].isHexDigit {
                        hex.append(chars[j])
                        j += 1
                    }
                    if !hex.isEmpty, let code = UInt32(hex, radix: 16), let scalar = UnicodeScalar(code) {
                        out.append(Character(scalar))
                        i = j
                    } else {
                        out.append("\\")
                        out.append(next)
                        i += 2
                    }
                case "0"..."7":
                    var oct = ""
                    var j = i + 1
                    while j < chars.count && oct.count < 3 && chars[j] >= "0" && chars[j] <= "7" {
                        oct.append(chars[j])
                        j += 1
                    }
                    if let code = UInt32(oct, radix: 8), let scalar = UnicodeScalar(code) {
                        out.append(Character(scalar))
                        i = j
                    } else {
                        out.append(next)
                        i += 2
                    }
                default:
                    out.append("\\")
                    out.append(next)
                    i += 2
                }
                continue
            }
            out.append(ch)
            i += 1
        }

        return (out, i, false)
    }

    private static func isValidShellIdentifier(_ s: String) -> Bool {
        guard let first = s.first, first.isASCII && (first.isLetter || first == "_") else {
            return false
        }
        return s.dropFirst().allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }
}
