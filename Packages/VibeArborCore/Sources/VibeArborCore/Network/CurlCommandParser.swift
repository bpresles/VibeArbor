import Foundation

/// Parsed representation of a `curl` command-line invocation.
public struct ParsedCurlCommand: Sendable, Equatable {
    public var silent = false
    public var showError = false
    public var includeHeaders = false
    public var headOnly = false
    public var followRedirects = false
    public var failOnHTTPError = false
    public var explicitMethod: String?
    public var headers: [(name: String, value: String)] = []
    public var bodyData: Data?
    public var outputPath: String?
    public var maxTimeSeconds: TimeInterval?
    public var writeOutFormat: String?
    public var userAgent: String?
    public var urls: [String] = []

    public static func == (lhs: ParsedCurlCommand, rhs: ParsedCurlCommand) -> Bool {
        lhs.silent == rhs.silent
            && lhs.showError == rhs.showError
            && lhs.includeHeaders == rhs.includeHeaders
            && lhs.headOnly == rhs.headOnly
            && lhs.followRedirects == rhs.followRedirects
            && lhs.failOnHTTPError == rhs.failOnHTTPError
            && lhs.explicitMethod == rhs.explicitMethod
            && lhs.headers.count == rhs.headers.count
            && zip(lhs.headers, rhs.headers).allSatisfy { $0.name == $1.name && $0.value == $1.value }
            && lhs.bodyData == rhs.bodyData
            && lhs.outputPath == rhs.outputPath
            && lhs.maxTimeSeconds == rhs.maxTimeSeconds
            && lhs.writeOutFormat == rhs.writeOutFormat
            && lhs.userAgent == rhs.userAgent
            && lhs.urls == rhs.urls
    }

    public var resolvedMethod: String {
        if let explicitMethod { return explicitMethod }
        if headOnly { return "HEAD" }
        if bodyData != nil { return "POST" }
        return "GET"
    }

    public var primaryURL: String {
        urls.first ?? ""
    }
}

/// Errors raised when parsing a `curl` invocation.
public enum CurlArgumentError: Error, LocalizedError, Sendable, Equatable {
    case unsafeFlag(String)
    case missingValue(String)
    case missingURL
    case multipleURLs(Int)
    case invalidNumber(flag: String, value: String)

    public var errorDescription: String? {
        switch self {
        case let .unsafeFlag(flag):
            return "flag '\(flag)' is disabled in VibeArbor sandboxed curl"
        case let .missingValue(flag):
            return "option '\(flag)' requires a parameter"
        case .missingURL:
            return "no URL specified"
        case let .multipleURLs(count):
            return "multiple target URLs (\(count)) are not supported in a single curl invocation"
        case let .invalidNumber(flag, value):
            return "invalid numeric value '\(value)' for '\(flag)'"
        }
    }
}

/// Shared `curl` flag & URL parser used by both `WebFetchService.executeCurl` and `ACPPermissionPolicy`.
public enum CurlCommandParser: Sendable {
    public struct ExtractedTarget: Sendable, Equatable {
        public let url: String
        public let host: String?
    }

    private static let rejectedFlags: Set<String> = [
        "--config", "-K", "--unix-socket", "--libcurl", "-T", "--upload-file",
        "--netrc", "--netrc-file", "-x", "--proxy", "--socks5", "--socks4",
        "-D", "--dump-header",
    ]

    /// Strict parser for `WebFetchService.executeCurl`: rejects unsafe flags and multiple target URLs.
    public static func parse(_ rawArgv: [String]) throws -> ParsedCurlCommand {
        let parsed = try parseInternal(rawArgv, tolerant: false)
        guard !parsed.urls.isEmpty else {
            throw CurlArgumentError.missingURL
        }
        if parsed.urls.count > 1 {
            throw CurlArgumentError.multipleURLs(parsed.urls.count)
        }
        return parsed
    }

    /// Extracts all target URLs and normalized hosts from a single `curl` command segment (or bare URL list).
    public static func extractURLsAndHosts(fromSegment segment: String) -> [ExtractedTarget] {
        let tokens = shellSplitTokens(segment)
        guard !tokens.isEmpty else { return [] }
        guard let parsed = try? parseInternal(tokens, tolerant: true) else {
            return []
        }
        return parsed.urls.map { rawURL in
            ExtractedTarget(url: rawURL, host: normalizedHost(fromURLToken: rawURL))
        }
    }

    /// Extracts all target URLs and normalized hosts across all `curl` segments in a shell command line.
    public static func extractAllCurlTargets(fromCommandLine commandLine: String?) -> [ExtractedTarget] {
        guard let raw = commandLine?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return []
        }
        var results: [ExtractedTarget] = []
        for segment in splitShellSegments(raw) {
            let tokens = shellSplitTokens(segment)
            guard let cmd = tokens.first?.lowercased(), isCurlBinary(cmd) else { continue }
            results.append(contentsOf: extractURLsAndHosts(fromSegment: segment))
        }
        return results
    }

    /// Returns `true` when the command token invokes `curl` (`curl` or `/.../curl`).
    public static func isCurlBinary(_ commandToken: String) -> Bool {
        let lower = commandToken.lowercased()
        return lower == "curl" || lower.hasSuffix("/curl")
    }

    public static func normalizedHost(fromURLToken token: String) -> String? {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://"),
           let parsedHost = URL(string: trimmed)?.host
        {
            return normalizeHostString(parsedHost)
        }
        return nil
    }

    public static func normalizeHostString(_ rawHost: String) -> String? {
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

    /// Splits a shell command line on `;`, `\n`, `|`, `||`, `&`, `&&` while respecting single/double quotes.
    public static func splitShellSegments(_ commandLine: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var quote: Character?
        let chars = Array(commandLine)
        var i = 0

        while i < chars.count {
            let c = chars[i]
            if let activeQuote = quote {
                if c == "\\" && activeQuote == "\"" && i + 1 < chars.count {
                    current.append(c)
                    current.append(chars[i + 1])
                    i += 2
                    continue
                }
                if c == activeQuote {
                    quote = nil
                }
                current.append(c)
                i += 1
                continue
            }

            if c == "'" || c == "\"" {
                quote = c
                current.append(c)
                i += 1
                continue
            }

            if c == ";" || c == "\n" || c == "|" || c == "&" {
                let nextIsSame = (i + 1 < chars.count) && (chars[i + 1] == c) && (c == "|" || c == "&")
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    segments.append(trimmed)
                }
                current = ""
                i += nextIsSame ? 2 : 1
                continue
            }

            current.append(c)
            i += 1
        }

        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            segments.append(tail)
        }
        return segments
    }

    /// Tokenizes a shell command segment respecting single/double quotes and backslash escapes.
    public static func shellSplitTokens(_ commandLine: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var hasTokenStarted = false
        var quote: Character?
        let chars = Array(commandLine)
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if let active = quote {
                if ch == "\\" && active == "\"" && i + 1 < chars.count {
                    let next = chars[i + 1]
                    if next == "\"" || next == "\\" || next == "$" {
                        current.append(next)
                        i += 2
                        continue
                    }
                }
                if ch == active {
                    quote = nil
                } else {
                    current.append(ch)
                }
            } else if ch == "\\" && i + 1 < chars.count {
                hasTokenStarted = true
                current.append(chars[i + 1])
                i += 2
                continue
            } else if ch == "\"" || ch == "'" {
                hasTokenStarted = true
                quote = ch
            } else if ch.isWhitespace {
                if hasTokenStarted || !current.isEmpty {
                    tokens.append(current)
                    current = ""
                    hasTokenStarted = false
                }
            } else {
                hasTokenStarted = true
                current.append(ch)
            }
            i += 1
        }
        if hasTokenStarted || !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    // MARK: - Core Flag Parser

    private static func parseInternal(_ rawArgv: [String], tolerant: Bool) throws -> ParsedCurlCommand {
        let args: [String]
        if let first = rawArgv.first, isCurlBinary(first) {
            args = Array(rawArgv.dropFirst())
        } else {
            args = rawArgv
        }

        var parsed = ParsedCurlCommand()
        var index = 0
        var endOfFlags = false

        func takeValue(flag: String, inlineValue: String?) throws -> String? {
            if let inlineValue, !inlineValue.isEmpty {
                return inlineValue
            }
            if let inlineValue, inlineValue.isEmpty && flag.hasPrefix("--") {
                return ""
            }
            index += 1
            guard index < args.count else {
                if tolerant { return nil }
                throw CurlArgumentError.missingValue(flag)
            }
            return args[index]
        }

        while index < args.count {
            let arg = args[index]
            if endOfFlags {
                parsed.urls.append(arg)
                index += 1
                continue
            }

            if arg == "--" {
                endOfFlags = true
                index += 1
                continue
            }

            if !tolerant,
               rejectedFlags.contains(arg) || rejectedFlags.contains(where: { arg.hasPrefix($0 + "=") })
            {
                throw CurlArgumentError.unsafeFlag(arg)
            }

            if arg.hasPrefix("--") {
                let parts = arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let flag = String(parts[0])
                let inlineVal = parts.count == 2 ? String(parts[1]) : nil

                switch flag {
                case "--silent":
                    parsed.silent = true
                case "--show-error":
                    parsed.showError = true
                case "--include":
                    parsed.includeHeaders = true
                case "--head":
                    parsed.headOnly = true
                case "--location":
                    parsed.followRedirects = true
                case "--fail":
                    parsed.failOnHTTPError = true
                case "--url":
                    if let urlVal = try takeValue(flag: flag, inlineValue: inlineVal), !urlVal.isEmpty {
                        parsed.urls.append(urlVal)
                    }
                case "--request":
                    if let methodVal = try takeValue(flag: flag, inlineValue: inlineVal) {
                        parsed.explicitMethod = methodVal.uppercased()
                    }
                case "--header":
                    if let header = try takeValue(flag: flag, inlineValue: inlineVal),
                       let pair = splitHeader(header)
                    {
                        parsed.headers.append(pair)
                    }
                case "--data", "--data-raw", "--data-binary":
                    if let payload = try takeValue(flag: flag, inlineValue: inlineVal) {
                        parsed.bodyData = Data(payload.utf8)
                    }
                case "--output":
                    parsed.outputPath = try takeValue(flag: flag, inlineValue: inlineVal)
                case "--max-time":
                    if let rawVal = try takeValue(flag: flag, inlineValue: inlineVal) {
                        guard let secs = TimeInterval(rawVal), secs.isFinite, secs > 0 else {
                            if tolerant { break }
                            throw CurlArgumentError.invalidNumber(flag: flag, value: rawVal)
                        }
                        parsed.maxTimeSeconds = secs
                    }
                case "--write-out":
                    parsed.writeOutFormat = try takeValue(flag: flag, inlineValue: inlineVal)
                case "--user-agent":
                    parsed.userAgent = try takeValue(flag: flag, inlineValue: inlineVal)
                case "--config", "--unix-socket", "--libcurl", "--upload-file",
                     "--netrc", "--netrc-file", "--proxy", "--socks5", "--socks4", "--dump-header",
                     "--connect-timeout":
                    _ = try takeValue(flag: flag, inlineValue: inlineVal)
                default:
                    if !tolerant {
                        throw CurlArgumentError.unsafeFlag(flag)
                    }
                }
                index += 1
                continue
            }

            if arg.hasPrefix("-") && arg.count >= 2 {
                let chars = Array(arg.dropFirst())
                var ci = 0
                while ci < chars.count {
                    let ch = chars[ci]
                    let flagStr = "-\(ch)"
                    let rest = ci + 1 < chars.count ? String(chars[(ci + 1)...]) : nil

                    switch ch {
                    case "s":
                        parsed.silent = true
                    case "S":
                        parsed.showError = true
                    case "i":
                        parsed.includeHeaders = true
                    case "I":
                        parsed.headOnly = true
                    case "L":
                        parsed.followRedirects = true
                    case "f":
                        parsed.failOnHTTPError = true
                    case "K", "T", "x", "D":
                        if !tolerant {
                            throw CurlArgumentError.unsafeFlag(flagStr)
                        }
                        _ = try takeValue(flag: flagStr, inlineValue: rest)
                        ci = chars.count
                    case "X":
                        if let val = try takeValue(flag: flagStr, inlineValue: rest) {
                            parsed.explicitMethod = val.uppercased()
                        }
                        ci = chars.count
                    case "H":
                        if let header = try takeValue(flag: flagStr, inlineValue: rest),
                           let pair = splitHeader(header)
                        {
                            parsed.headers.append(pair)
                        }
                        ci = chars.count
                    case "d":
                        if let payload = try takeValue(flag: flagStr, inlineValue: rest) {
                            parsed.bodyData = Data(payload.utf8)
                        }
                        ci = chars.count
                    case "o":
                        parsed.outputPath = try takeValue(flag: flagStr, inlineValue: rest)
                        ci = chars.count
                    case "m":
                        if let rawVal = try takeValue(flag: flagStr, inlineValue: rest) {
                            guard let secs = TimeInterval(rawVal), secs.isFinite, secs > 0 else {
                                if tolerant {
                                    ci = chars.count
                                    break
                                }
                                throw CurlArgumentError.invalidNumber(flag: flagStr, value: rawVal)
                            }
                            parsed.maxTimeSeconds = secs
                        }
                        ci = chars.count
                    case "w":
                        parsed.writeOutFormat = try takeValue(flag: flagStr, inlineValue: rest)
                        ci = chars.count
                    case "A", "u":
                        let val = try takeValue(flag: flagStr, inlineValue: rest)
                        if ch == "A" { parsed.userAgent = val }
                        ci = chars.count
                    default:
                        if !tolerant {
                            throw CurlArgumentError.unsafeFlag(flagStr)
                        }
                    }
                    ci += 1
                }
                index += 1
                continue
            }

            parsed.urls.append(arg)
            index += 1
        }

        return parsed
    }

    private static func splitHeader(_ raw: String) -> (name: String, value: String)? {
        guard let colonIdx = raw.firstIndex(of: ":") else { return nil }
        let name = String(raw[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let value = String(raw[raw.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
        return (name, value)
    }
}
