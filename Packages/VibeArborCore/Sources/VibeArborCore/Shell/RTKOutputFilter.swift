import Foundation

/// Structured compression result matching `vibearbor_shell_rtk_compress` JSON output.
public struct RTKCompressionResult: Codable, Sendable, Equatable {
    public let output: String
    public let rawChars: Int
    public let compressedChars: Int
    public let estimatedTokensSaved: Int
    public let applied: Bool
    public let rule: String

    public init(
        output: String,
        rawChars: Int,
        compressedChars: Int,
        estimatedTokensSaved: Int,
        applied: Bool,
        rule: String
    ) {
        self.output = output
        self.rawChars = rawChars
        self.compressedChars = compressedChars
        self.estimatedTokensSaved = estimatedTokensSaved
        self.applied = applied
        self.rule = rule
    }
}

/// Per-category RTK compression statistics matching `vibearbor_shell_rtk_stats_json`.
public struct RTKCategoryStats: Codable, Sendable, Equatable {
    public let commands: Int
    public let rawChars: Int
    public let compressedChars: Int
    public let estimatedTokensSaved: Int
    public let savingsPercent: Double

    public init(
        commands: Int = 0,
        rawChars: Int = 0,
        compressedChars: Int = 0,
        estimatedTokensSaved: Int = 0,
        savingsPercent: Double = 0.0
    ) {
        self.commands = commands
        self.rawChars = rawChars
        self.compressedChars = compressedChars
        self.estimatedTokensSaved = estimatedTokensSaved
        self.savingsPercent = savingsPercent
    }
}

/// Aggregate RTK compression statistics snapshot matching `vibearbor_shell_rtk_stats_json`.
public struct RTKStatsSnapshot: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let maxChars: Int
    public let commandsFiltered: Int
    public let rawChars: Int
    public let compressedChars: Int
    public let estimatedTokensSaved: Int
    public let savingsPercent: Double
    public let categories: [String: RTKCategoryStats]

    public init(
        enabled: Bool,
        maxChars: Int,
        commandsFiltered: Int,
        rawChars: Int,
        compressedChars: Int,
        estimatedTokensSaved: Int,
        savingsPercent: Double,
        categories: [String: RTKCategoryStats]
    ) {
        self.enabled = enabled
        self.maxChars = maxChars
        self.commandsFiltered = commandsFiltered
        self.rawChars = rawChars
        self.compressedChars = compressedChars
        self.estimatedTokensSaved = estimatedTokensSaved
        self.savingsPercent = savingsPercent
        self.categories = categories
    }
}

/// Abstraction over RTK (Rust Token Killer) output compression and statistics tracking.
public protocol RTKOutputFiltering: Sendable {
    func compress(command: String, output: String, maxChars: Int, forceEnable: Bool) -> RTKCompressionResult
    func isEnabled() -> Bool
    func setEnabled(_ enabled: Bool)
    func setStatsPath(_ path: String?)
    func stats() -> RTKStatsSnapshot
}

public extension RTKOutputFiltering {
    func setStatsPath(_ path: String?) {}
}

/// Per-tool hard character limits for RTK compression before LLM consumption.
public enum RTKToolLimits {
    public static let defaultMaxChars: Int = 24_000
    public static let readMaxChars: Int = 48_000

    public static func maxChars(forToolName name: String) -> Int {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "read"
            || lower == "read_file"
            || lower == "readfile"
            || lower == "hashline_read"
            || lower == "read_hashline"
            || lower.hasPrefix("read_")
            || lower.hasSuffix("_read")
        {
            return readMaxChars
        }
        return defaultMaxChars
    }

    /// Returns `true` when `commandLine` invokes the `rtk` shell builtin (`rtk`, `rtk status`, `&&rtk off`, `(rtk gain)`, etc.).
    public static func invokesRTKBuiltin(_ commandLine: String) -> Bool {
        commandLine.range(
            of: #"(?:^|[\s;|&(])rtk(?=$|[\s;|&)])"#,
            options: .regularExpression
        ) != nil
    }

    /// UTF-8-safe head+tail character cap that preserves all formatting (trailing spaces, blank lines, JSON indentation) verbatim.
    public static func truncatePreservingFormatting(
        _ input: String,
        maxChars: Int = readMaxChars
    ) -> String {
        guard maxChars > 0 else {
            return ""
        }
        let totalChars = input.count
        guard totalChars > maxChars else {
            return input
        }

        var budget = max(0, maxChars - 56)
        for _ in 0..<4 {
            let omitted = max(0, totalChars - budget)
            let marker = "\n...[RTK truncated \(omitted) chars / ~\(omitted / 4) tokens]...\n"
            let markerChars = marker.count
            if markerChars >= maxChars {
                return String(input.prefix(maxChars))
            }
            let exactBudget = maxChars - markerChars
            if exactBudget == budget {
                let headChars = (exactBudget * 65) / 100
                let tailChars = exactBudget - headChars
                return String(input.prefix(headChars)) + marker + String(input.suffix(tailChars))
            }
            budget = exactBudget
        }

        let omitted = max(0, totalChars - budget)
        let marker = "\n...[RTK truncated \(omitted) chars / ~\(omitted / 4) tokens]...\n"
        let markerChars = marker.count
        if markerChars >= maxChars {
            return String(input.prefix(maxChars))
        }
        let remaining = maxChars - markerChars
        let headChars = (remaining * 65) / 100
        let tailChars = remaining - headChars
        return String(input.prefix(headChars)) + marker + String(input.suffix(tailChars))
    }
}

/// UserDefaults-backed persistence for the global RTK compression toggle.
public enum RTKPreferences {
    public static let enabledKey = "vibearbor.rtk.enabled"

    public static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: enabledKey) != nil else {
            return true
        }
        return defaults.bool(forKey: enabledKey)
    }

    public static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
    }
}

/// Pure-Swift RTK output filter used in macOS unit tests and as a fallback when FFI is unavailable.
public final class FallbackRTKOutputFilter: RTKOutputFiltering, @unchecked Sendable {
    private static let families: [String] = ["git", "test", "install", "lint", "search", "other"]

    private struct CategoryAccumulator {
        var commands: Int = 0
        var rawChars: Int = 0
        var compressedChars: Int = 0
        var estimatedTokensSaved: Int = 0
    }

    private let lock = NSLock()
    private var enabled: Bool
    private var statsPath: String?
    private var commandsFiltered: Int = 0
    private var totalRawChars: Int = 0
    private var totalCompressedChars: Int = 0
    private var totalEstimatedTokensSaved: Int = 0
    private var categoryAccumulators: [String: CategoryAccumulator]

    public init(enabled: Bool = true) {
        self.enabled = enabled
        var initial: [String: CategoryAccumulator] = [:]
        for family in Self.families {
            initial[family] = CategoryAccumulator()
        }
        self.categoryAccumulators = initial
    }

    public func compress(
        command: String,
        output: String,
        maxChars: Int = RTKToolLimits.defaultMaxChars,
        forceEnable: Bool = false
    ) -> RTKCompressionResult {
        let currentlyEnabled = lock.withLock { enabled }
        let rawChars = output.count
        let (family, rule) = Self.classifyCommand(command)

        guard forceEnable || currentlyEnabled else {
            return RTKCompressionResult(
                output: output,
                rawChars: rawChars,
                compressedChars: rawChars,
                estimatedTokensSaved: 0,
                applied: false,
                rule: "disabled"
            )
        }

        let stripped = Self.stripANSIAndNormalizeCR(output)
        let deduplicated = Self.collapseDuplicateLines(stripped)
        let limit = maxChars <= 0 ? RTKToolLimits.defaultMaxChars : maxChars
        let capped = Self.enforceMaxChars(deduplicated, maxChars: limit)

        let compressedChars = capped.count
        let estimatedTokensSaved = max(0, rawChars - compressedChars) / 4
        let applied = capped != output

        lock.withLock {
            commandsFiltered += 1
            totalRawChars += rawChars
            totalCompressedChars += compressedChars
            totalEstimatedTokensSaved += estimatedTokensSaved

            let categoryKey = Self.families.contains(family) ? family : "other"
            var acc = categoryAccumulators[categoryKey] ?? CategoryAccumulator()
            acc.commands += 1
            acc.rawChars += rawChars
            acc.compressedChars += compressedChars
            acc.estimatedTokensSaved += estimatedTokensSaved
            categoryAccumulators[categoryKey] = acc
        }

        return RTKCompressionResult(
            output: capped,
            rawChars: rawChars,
            compressedChars: compressedChars,
            estimatedTokensSaved: estimatedTokensSaved,
            applied: applied,
            rule: rule
        )
    }

    public func isEnabled() -> Bool {
        lock.withLock { enabled }
    }

    public func setEnabled(_ enabled: Bool) {
        lock.withLock {
            self.enabled = enabled
        }
    }

    public func setStatsPath(_ path: String?) {
        lock.withLock {
            self.statsPath = path
        }
    }

    public func stats() -> RTKStatsSnapshot {
        lock.withLock {
            var categories: [String: RTKCategoryStats] = [:]
            for family in Self.families {
                let acc = categoryAccumulators[family] ?? CategoryAccumulator()
                categories[family] = RTKCategoryStats(
                    commands: acc.commands,
                    rawChars: acc.rawChars,
                    compressedChars: acc.compressedChars,
                    estimatedTokensSaved: acc.estimatedTokensSaved,
                    savingsPercent: Self.savingsPercent(
                        rawChars: acc.rawChars,
                        compressedChars: acc.compressedChars
                    )
                )
            }

            return RTKStatsSnapshot(
                enabled: enabled,
                maxChars: RTKToolLimits.defaultMaxChars,
                commandsFiltered: commandsFiltered,
                rawChars: totalRawChars,
                compressedChars: totalCompressedChars,
                estimatedTokensSaved: totalEstimatedTokensSaved,
                savingsPercent: Self.savingsPercent(
                    rawChars: totalRawChars,
                    compressedChars: totalCompressedChars
                ),
                categories: categories
            )
        }
    }

    // MARK: - Internal Text Processing

    static func stripANSIAndNormalizeCR(_ input: String) -> String {
        let bytes = Array(input.utf8)
        var cleanedBytes: [UInt8] = []
        cleanedBytes.reserveCapacity(bytes.count)

        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x1B {
                index = skipEscapeSequence(bytes: bytes, escIndex: index)
            } else {
                cleanedBytes.append(bytes[index])
                index += 1
            }
        }

        let noANSI = String(decoding: cleanedBytes, as: UTF8.self)
        guard noANSI.contains("\r") else {
            return noANSI
        }

        var normalized = ""
        normalized.reserveCapacity(noANSI.count)
        let lines = noANSI.split(separator: "\n", omittingEmptySubsequences: false)
        for (lineIndex, segment) in lines.enumerated() {
            var trimmedCR = String(segment)
            while trimmedCR.hasSuffix("\r") {
                trimmedCR.removeLast()
            }
            if let lastCR = trimmedCR.lastIndex(of: "\r") {
                let afterCR = trimmedCR.index(after: lastCR)
                normalized.append(contentsOf: trimmedCR[afterCR...])
            } else {
                normalized.append(contentsOf: trimmedCR)
            }
            if lineIndex < lines.count - 1 {
                normalized.append("\n")
            }
        }
        return normalized
    }

    private static func skipEscapeSequence(bytes: [UInt8], escIndex: Int) -> Int {
        let count = bytes.count
        guard escIndex + 1 < count else {
            return count
        }
        switch bytes[escIndex + 1] {
        case 0x5B: // CSI: ESC [ ... final byte 0x40...0x7E
            var j = escIndex + 2
            while j < count {
                if (0x40...0x7E).contains(bytes[j]) {
                    return j + 1
                }
                j += 1
            }
            return count
        case 0x5D: // OSC: ESC ] ... BEL (0x07) or ST (ESC \)
            var j = escIndex + 2
            while j < count {
                if bytes[j] == 0x07 {
                    return j + 1
                }
                if bytes[j] == 0x1B && j + 1 < count && bytes[j + 1] == 0x5C {
                    return j + 2
                }
                j += 1
            }
            return count
        case 0x28, 0x29, 0x2A, 0x2B: // 3-byte G0-G3 charset sequence
            return min(escIndex + 3, count)
        default: // 2-byte ESC sequence
            return min(escIndex + 2, count)
        }
    }

    static func collapseDuplicateLines(_ input: String) -> String {
        guard !input.isEmpty else {
            return input
        }

        let hasTrailingNewline = input.hasSuffix("\n")
        var rawLines = input.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if hasTrailingNewline && rawLines.last == "" {
            rawLines.removeLast()
        }

        var outputLines: [String] = []
        var previousLine: String?
        var repeatCount = 0
        var blankRun = 0

        func flushRepeats() {
            guard let line = previousLine else { return }
            previousLine = nil
            if repeatCount >= 2 && (line.count * repeatCount > line.count + 18 || repeatCount >= 3) {
                outputLines.append("\(line) (repeated \(repeatCount)x)")
            } else {
                for _ in 0..<repeatCount {
                    outputLines.append(line)
                }
            }
            repeatCount = 0
        }

        for rawLine in rawLines {
            var line = rawLine
            while let last = line.last, last == " " || last == "\t" {
                line.removeLast()
            }

            if line.isEmpty {
                flushRepeats()
                blankRun += 1
                if blankRun == 1 {
                    outputLines.append("")
                }
                continue
            }
            blankRun = 0

            if previousLine == line {
                repeatCount += 1
            } else {
                flushRepeats()
                previousLine = line
                repeatCount = 1
            }
        }
        flushRepeats()

        var result = outputLines.joined(separator: "\n")
        if hasTrailingNewline && !result.isEmpty {
            result.append("\n")
        }
        return result
    }

    static func enforceMaxChars(_ input: String, maxChars: Int) -> String {
        let limit = maxChars <= 0 ? RTKToolLimits.defaultMaxChars : maxChars
        return RTKToolLimits.truncatePreservingFormatting(input, maxChars: limit)
    }

    private static func classifyCommand(_ command: String) -> (family: String, rule: String) {
        let tokens = command
            .split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'\"")) }
            .filter { !$0.isEmpty }
        guard let first = tokens.first else {
            return ("other", "other")
        }
        let tool = (first as NSString).lastPathComponent.lowercased()
        let second = tokens.dropFirst().first?.lowercased()

        switch tool {
        case "git":
            switch second {
            case "status": return ("git", "git-status")
            case "diff", "show": return ("git", "git-diff")
            case "log": return ("git", "git-log")
            default: return ("git", "git")
            }
        case "vitest", "jest", "pytest":
            return ("test", "test")
        case "cargo":
            if second == "test" { return ("test", "test") }
            if second == "clippy" || second == "check" { return ("lint", "lint") }
            return ("other", "other")
        case "bun", "npm", "pnpm", "yarn":
            if second == "test" || second == "t" { return ("test", "test") }
            if second == "install" || second == "i" || second == "add" || second == "ci" {
                return ("install", "install")
            }
            if second == "check" { return ("lint", "lint") }
            return ("other", "other")
        case "tsc", "eslint", "biome":
            return ("lint", "lint")
        case "ls", "find", "fd", "rg", "grep":
            return ("search", "search")
        default:
            return ("other", "other")
        }
    }

    private static func savingsPercent(rawChars: Int, compressedChars: Int) -> Double {
        guard rawChars > 0 else { return 0.0 }
        let saved = max(0, rawChars - compressedChars)
        let pct = (Double(saved) * 100.0) / Double(rawChars)
        return (pct * 10.0).rounded() / 10.0
    }
}
