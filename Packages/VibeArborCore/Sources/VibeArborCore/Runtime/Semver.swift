import Foundation

/// A parsed SemVer 2.0.0 version (with npm-compatible `v` prefix tolerance).
public struct SemverVersion: Comparable, Hashable, Sendable, Codable, CustomStringConvertible {
    public enum PrereleaseIdentifier: Hashable, Sendable, Codable, Comparable, CustomStringConvertible {
        case numeric(Int)
        case alphanumeric(String)

        public var description: String {
            switch self {
            case let .numeric(value):
                return String(value)
            case let .alphanumeric(value):
                return value
            }
        }

        public static func < (lhs: PrereleaseIdentifier, rhs: PrereleaseIdentifier) -> Bool {
            switch (lhs, rhs) {
            case let (.numeric(a), .numeric(b)):
                return a < b
            case (.numeric, .alphanumeric):
                // SemVer 2.0.0 §11.4.3: numeric identifiers always have lower precedence than non-numeric.
                return true
            case (.alphanumeric, .numeric):
                return false
            case let (.alphanumeric(a), .alphanumeric(b)):
                return a < b
            }
        }
    }

    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: [PrereleaseIdentifier]
    public let build: [String]

    public init(
        major: Int,
        minor: Int,
        patch: Int,
        prerelease: [PrereleaseIdentifier] = [],
        build: [String] = []
    ) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
        self.build = build
    }

    public var isPrerelease: Bool {
        !prerelease.isEmpty
    }

    public var description: String {
        var result = "\(major).\(minor).\(patch)"
        if !prerelease.isEmpty {
            result += "-" + prerelease.map(\.description).joined(separator: ".")
        }
        if !build.isEmpty {
            result += "+" + build.joined(separator: ".")
        }
        return result
    }

    public static func == (lhs: SemverVersion, rhs: SemverVersion) -> Bool {
        lhs.major == rhs.major
            && lhs.minor == rhs.minor
            && lhs.patch == rhs.patch
            && lhs.prerelease == rhs.prerelease
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(major)
        hasher.combine(minor)
        hasher.combine(patch)
        hasher.combine(prerelease)
    }

    public static func < (lhs: SemverVersion, rhs: SemverVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        switch (lhs.prerelease.isEmpty, rhs.prerelease.isEmpty) {
        case (true, true):
            return false
        case (false, true):
            // Prerelease has lower precedence than normal version.
            return true
        case (true, false):
            return false
        case (false, false):
            for (a, b) in zip(lhs.prerelease, rhs.prerelease) {
                if a != b { return a < b }
            }
            return lhs.prerelease.count < rhs.prerelease.count
        }
    }

    /// Parses a strict SemVer version string (tolerating leading `v` or `=` and whitespace).
    public static func parse(_ raw: String) -> SemverVersion? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.hasPrefix("=") {
            s.removeFirst()
            s = s.trimmingCharacters(in: .whitespaces)
        }
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }

        var buildParts: [String] = []
        if let plusIdx = s.firstIndex(of: "+") {
            let buildRaw = String(s[s.index(after: plusIdx)...])
            s = String(s[..<plusIdx])
            guard !buildRaw.isEmpty else { return nil }
            let split = buildRaw.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard split.allSatisfy({ isValidIdentifier($0) }) else { return nil }
            buildParts = split
        }

        var prereleaseParts: [PrereleaseIdentifier] = []
        if let dashIdx = s.firstIndex(of: "-") {
            let preRaw = String(s[s.index(after: dashIdx)...])
            s = String(s[..<dashIdx])
            guard let parsedPre = parsePrereleaseIdentifiers(preRaw) else { return nil }
            prereleaseParts = parsedPre
        }

        let core = s.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard core.count == 3,
              let major = parseNonNegativeInt(core[0]),
              let minor = parseNonNegativeInt(core[1]),
              let patch = parseNonNegativeInt(core[2])
        else {
            return nil
        }

        return SemverVersion(
            major: major,
            minor: minor,
            patch: patch,
            prerelease: prereleaseParts,
            build: buildParts
        )
    }

    static func parseNonNegativeInt(_ token: String) -> Int? {
        guard !token.isEmpty, token.allSatisfy(\.isASCII), token.allSatisfy(\.isNumber) else {
            return nil
        }
        if token.count > 1 && token.hasPrefix("0") {
            return nil
        }
        return Int(token)
    }

    static func parsePrereleaseIdentifiers(_ raw: String) -> [PrereleaseIdentifier]? {
        guard !raw.isEmpty else { return nil }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        var result: [PrereleaseIdentifier] = []
        result.reserveCapacity(parts.count)
        for part in parts {
            guard isValidIdentifier(part) else { return nil }
            if part.allSatisfy(\.isASCII) && part.allSatisfy(\.isNumber) {
                if part.count > 1 && part.hasPrefix("0") {
                    // npm tolerates leading zeros in prerelease or treats as alphanumeric; treat as numeric if valid else alphanumeric
                    result.append(.alphanumeric(part))
                } else if let n = Int(part) {
                    result.append(.numeric(n))
                } else {
                    result.append(.alphanumeric(part))
                }
            } else {
                result.append(.alphanumeric(part))
            }
        }
        return result
    }

    private static func isValidIdentifier(_ part: String) -> Bool {
        guard !part.isEmpty else { return false }
        return part.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-"
        }
    }
}

/// Comparison primitive used inside a `SemverRange`.
public struct SemverComparator: Equatable, Sendable {
    public enum Operator: String, Equatable, Sendable {
        case equal = "="
        case lessThan = "<"
        case lessThanOrEqual = "<="
        case greaterThan = ">"
        case greaterThanOrEqual = ">="
    }

    public let op: Operator
    public let version: SemverVersion

    public init(op: Operator, version: SemverVersion) {
        self.op = op
        self.version = version
    }

    public func satisfies(_ candidate: SemverVersion) -> Bool {
        switch op {
        case .equal:
            return candidate == version
        case .lessThan:
            return candidate < version
        case .lessThanOrEqual:
            return candidate <= version
        case .greaterThan:
            return candidate > version
        case .greaterThanOrEqual:
            return candidate >= version
        }
    }
}

/// Workspace dependency specifier (`workspace:*`, `workspace:^`, `workspace:~`, or `workspace:<range>`).
public enum WorkspaceVersionSpec: Equatable, Sendable {
    case any
    case caret(SemverRange?)
    case tilde(SemverRange?)
    case range(SemverRange)

    public func matches(workspaceVersion: SemverVersion?) -> Bool {
        switch self {
        case .any:
            return true
        case let .caret(explicitRange):
            if let explicitRange {
                guard let workspaceVersion else { return false }
                return explicitRange.satisfies(workspaceVersion)
            }
            return true
        case let .tilde(explicitRange):
            if let explicitRange {
                guard let workspaceVersion else { return false }
                return explicitRange.satisfies(workspaceVersion)
            }
            return true
        case let .range(range):
            guard let workspaceVersion else { return false }
            return range.satisfies(workspaceVersion)
        }
    }

    /// Expands a `workspace:` protocol specifier into a concrete npm range using the target workspace's version.
    public func resolvedRange(forWorkspaceVersion version: SemverVersion?) -> SemverRange {
        switch self {
        case .any:
            return SemverRange.any
        case let .caret(explicitRange):
            if let explicitRange { return explicitRange }
            if let version {
                return SemverRange.parse("^\(version.description)") ?? .any
            }
            return .any
        case let .tilde(explicitRange):
            if let explicitRange { return explicitRange }
            if let version {
                return SemverRange.parse("~\(version.description)") ?? .any
            }
            return .any
        case let .range(range):
            return range
        }
    }
}

/// Parsed dependency value from `package.json`.
public enum SemverDependencySpec: Equatable, Sendable {
    case semver(SemverRange)
    case npmAlias(packageName: String, range: SemverRange)
    case workspace(WorkspaceVersionSpec)
    case distTag(String)

    public static func parse(_ raw: String) -> SemverDependencySpec {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("npm:") {
            let body = String(trimmed.dropFirst(4))
            let (pkgName, rangeStr) = splitNpmAlias(body)
            let range = SemverRange.parse(rangeStr) ?? .any
            return .npmAlias(packageName: pkgName, range: range)
        }
        if trimmed.hasPrefix("workspace:") {
            let spec = parseWorkspaceBody(String(trimmed.dropFirst("workspace:".count)))
            return .workspace(spec)
        }
        if let range = SemverRange.parse(trimmed) {
            return .semver(range)
        }
        return .distTag(trimmed)
    }

    private static func splitNpmAlias(_ body: String) -> (String, String) {
        if body.hasPrefix("@") {
            if let slashIdx = body.firstIndex(of: "/") {
                let afterSlash = body.index(after: slashIdx)
                if let atIdx = body[afterSlash...].firstIndex(of: "@") {
                    return (String(body[..<atIdx]), String(body[body.index(after: atIdx)...]))
                }
            }
            return (body, "*")
        }
        if let atIdx = body.firstIndex(of: "@") {
            return (String(body[..<atIdx]), String(body[body.index(after: atIdx)...]))
        }
        return (body, "*")
    }

    static func parseWorkspaceBody(_ body: String) -> WorkspaceVersionSpec {
        let trimmed = body.trimmingCharacters(in: .whitespaces)
        if trimmed == "*" || trimmed.isEmpty {
            return .any
        }
        if trimmed == "^" {
            return .caret(nil)
        }
        if trimmed == "~" {
            return .tilde(nil)
        }
        if trimmed.hasPrefix("^") {
            return .caret(SemverRange.parse(trimmed))
        }
        if trimmed.hasPrefix("~") {
            return .tilde(SemverRange.parse(trimmed))
        }
        if let range = SemverRange.parse(trimmed) {
            return .range(range)
        }
        return .any
    }
}

/// Full npm SemVer range supporting `^`, `~`, `>=`, `<=`, `>`, `<`, `=`, `||`, space-AND, hyphen ranges, `x`/`X`/`*`, `npm:`, and `workspace:`.
public struct SemverRange: Equatable, Sendable {
    public struct ComparatorSet: Equatable, Sendable {
        public let comparators: [SemverComparator]

        public init(comparators: [SemverComparator]) {
            self.comparators = comparators
        }

        public func satisfies(_ candidate: SemverVersion, includePrerelease: Bool = false) -> Bool {
            for comparator in comparators {
                if !comparator.satisfies(candidate) {
                    return false
                }
            }
            if !includePrerelease && !candidate.prerelease.isEmpty {
                let allowedTuple = comparators.contains { comp in
                    !comp.version.prerelease.isEmpty
                        && comp.version.major == candidate.major
                        && comp.version.minor == candidate.minor
                        && comp.version.patch == candidate.patch
                }
                if !allowedTuple {
                    return false
                }
            }
            return true
        }
    }

    public static let any = SemverRange(
        raw: "*",
        comparatorSets: [ComparatorSet(comparators: [SemverComparator(op: .greaterThanOrEqual, version: SemverVersion(major: 0, minor: 0, patch: 0))])]
    )

    public let raw: String
    public let comparatorSets: [ComparatorSet]

    public init(raw: String, comparatorSets: [ComparatorSet]) {
        self.raw = raw
        self.comparatorSets = comparatorSets
    }

    public func satisfies(_ version: SemverVersion, includePrerelease: Bool = false) -> Bool {
        comparatorSets.contains { $0.satisfies(version, includePrerelease: includePrerelease) }
    }

    public func satisfies(_ versionString: String, includePrerelease: Bool = false) -> Bool {
        guard let parsed = SemverVersion.parse(versionString) else { return false }
        return satisfies(parsed, includePrerelease: includePrerelease)
    }

    public static func satisfies(_ versionString: String, range rangeString: String, includePrerelease: Bool = false) -> Bool {
        guard let version = SemverVersion.parse(versionString),
              let range = SemverRange.parse(rangeString)
        else {
            return false
        }
        return range.satisfies(version, includePrerelease: includePrerelease)
    }

    /// Selects the highest matching version, preferring non-prerelease versions unless only prereleases match.
    public func bestMatch(in versions: [SemverVersion]) -> SemverVersion? {
        let matching = versions.filter { satisfies($0) }
        guard !matching.isEmpty else { return nil }
        let stable = matching.filter { !$0.isPrerelease }
        if let highestStable = stable.max() {
            return highestStable
        }
        return matching.max()
    }

    public static func bestMatch(in versions: [SemverVersion], matching rangeString: String) -> SemverVersion? {
        guard let range = SemverRange.parse(rangeString) else { return nil }
        return range.bestMatch(in: versions)
    }

    public static func bestMatch(in versionStrings: [String], matching rangeString: String) -> String? {
        guard let range = SemverRange.parse(rangeString) else { return nil }
        let pairs: [(raw: String, parsed: SemverVersion)] = versionStrings.compactMap { raw in
            guard let parsed = SemverVersion.parse(raw) else { return nil }
            return (raw, parsed)
        }
        guard let best = range.bestMatch(in: pairs.map(\.parsed)) else { return nil }
        return pairs.first(where: { $0.parsed == best })?.raw
    }

    /// Parses an npm semver range string (including `npm:` alias range extraction and `workspace:` shortcuts).
    public static func parse(_ raw: String) -> SemverRange? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("npm:") {
            if case let .npmAlias(_, innerRange) = SemverDependencySpec.parse(trimmed) {
                return innerRange
            }
        }
        if trimmed.hasPrefix("workspace:") {
            let ws = SemverDependencySpec.parseWorkspaceBody(String(trimmed.dropFirst("workspace:".count)))
            return ws.resolvedRange(forWorkspaceVersion: nil)
        }

        if trimmed.isEmpty {
            return Self.any
        }

        let orBranches = splitByOr(trimmed)
        var sets: [ComparatorSet] = []
        for branch in orBranches {
            if branch.isEmpty {
                return nil
            }
            if let parsedSet = parseComparatorSet(branch) {
                sets.append(parsedSet)
            } else if orBranches.count > 1 && isDistTagIdentifier(branch) {
                // Skip dist-tag branches (e.g. `>=3.0.0 || insiders`) inside multi-branch unions,
                // while keeping single dist-tags (`"insiders"`) returning nil so they map to `.distTag`.
                continue
            } else {
                return nil
            }
        }
        return sets.isEmpty ? nil : SemverRange(raw: raw, comparatorSets: sets)
    }

    static func isDistTagIdentifier(_ branch: String) -> Bool {
        guard let first = branch.first, first.isASCII, first.isLetter else {
            return false
        }
        return branch.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "-" || ch == "_")
        }
    }

    // MARK: - Range Parsing Helpers

    private struct PartialVersion {
        let major: Int?
        let minor: Int?
        let patch: Int?
        let prerelease: [SemverVersion.PrereleaseIdentifier]
    }

    static func splitByOr(_ input: String) -> [String] {
        var branches: [String] = []
        var current = ""
        var i = input.startIndex
        while i < input.endIndex {
            let next = input.index(after: i)
            if input[i] == "|", next < input.endIndex, input[next] == "|" {
                branches.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                current = ""
                i = input.index(after: next)
            } else {
                current.append(input[i])
                i = next
            }
        }
        branches.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
        return branches
    }

    static func parseComparatorSet(_ rawBranch: String) -> ComparatorSet? {
        let branch = rawBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branch.isEmpty else {
            return nil
        }
        if branch == "*" || branch == "x" || branch == "X" {
            return Self.any.comparatorSets[0]
        }

        // Check hyphen range: `<partial1> - <partial2>` (requires whitespace on both sides of `-`)
        if let hyphenParts = splitHyphenRange(branch) {
            guard let lower = parsePartialVersion(hyphenParts.lower),
                  let upper = parsePartialVersion(hyphenParts.upper)
            else {
                return nil
            }
            var comparators: [SemverComparator] = []
            if let major = lower.major {
                comparators.append(SemverComparator(
                    op: .greaterThanOrEqual,
                    version: SemverVersion(
                        major: major,
                        minor: lower.minor ?? 0,
                        patch: lower.patch ?? 0,
                        prerelease: lower.prerelease
                    )
                ))
            }
            if let uMajor = upper.major {
                if let uMinor = upper.minor, let uPatch = upper.patch {
                    comparators.append(SemverComparator(
                        op: .lessThanOrEqual,
                        version: SemverVersion(
                            major: uMajor,
                            minor: uMinor,
                            patch: uPatch,
                            prerelease: upper.prerelease
                        )
                    ))
                } else if let uMinor = upper.minor {
                    comparators.append(SemverComparator(
                        op: .lessThan,
                        version: SemverVersion(major: uMajor, minor: uMinor + 1, patch: 0, prerelease: [.numeric(0)])
                    ))
                } else {
                    comparators.append(SemverComparator(
                        op: .lessThan,
                        version: SemverVersion(major: uMajor + 1, minor: 0, patch: 0, prerelease: [.numeric(0)])
                    ))
                }
            }
            return ComparatorSet(comparators: comparators)
        }

        // Normalize spaces between prefix operators and versions: `>= 1.2.3` -> `>=1.2.3`
        let normalizedTokens = tokenizeSpaceSeparated(branch)
        guard !normalizedTokens.isEmpty else { return nil }

        var allComparators: [SemverComparator] = []
        for token in normalizedTokens {
            guard let expanded = expandRangeToken(token) else {
                return nil
            }
            allComparators.append(contentsOf: expanded)
        }
        return ComparatorSet(comparators: allComparators)
    }

    private static func splitHyphenRange(_ branch: String) -> (lower: String, upper: String)? {
        guard let range = branch.range(of: #"\s+-\s+"#, options: .regularExpression) else {
            return nil
        }
        let lower = String(branch[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
        let upper = String(branch[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        // Make sure there isn't a second ` - `
        if upper.range(of: #"\s+-\s+"#, options: .regularExpression) != nil {
            return nil
        }
        guard !lower.isEmpty, !upper.isEmpty else { return nil }
        return (lower, upper)
    }

    private static func tokenizeSpaceSeparated(_ branch: String) -> [String] {
        let rawTokens = branch.split(whereSeparator: \.isWhitespace).map(String.init)
        var merged: [String] = []
        var i = 0
        let standaloneOps: Set<String> = [">=", "<=", ">", "<", "=", "^", "~", "~>"].map { $0 }.reduce(into: Set<String>()) { $0.insert($1) }
        while i < rawTokens.count {
            let tok = rawTokens[i]
            if standaloneOps.contains(tok), i + 1 < rawTokens.count {
                merged.append(tok + rawTokens[i + 1])
                i += 2
            } else {
                merged.append(tok)
                i += 1
            }
        }
        return merged
    }

    private static func expandRangeToken(_ token: String) -> [SemverComparator]? {
        if token == "*" || token == "x" || token == "X" {
            return [SemverComparator(op: .greaterThanOrEqual, version: SemverVersion(major: 0, minor: 0, patch: 0))]
        }

        if token.hasPrefix("^") {
            return expandCaret(String(token.dropFirst()))
        }
        if token.hasPrefix("~>") {
            return expandTilde(String(token.dropFirst(2)))
        }
        if token.hasPrefix("~") {
            return expandTilde(String(token.dropFirst()))
        }

        let op: SemverComparator.Operator?
        let body: String
        if token.hasPrefix(">=") {
            op = .greaterThanOrEqual
            body = String(token.dropFirst(2))
        } else if token.hasPrefix("<=") {
            op = .lessThanOrEqual
            body = String(token.dropFirst(2))
        } else if token.hasPrefix(">") {
            op = .greaterThan
            body = String(token.dropFirst(1))
        } else if token.hasPrefix("<") {
            op = .lessThan
            body = String(token.dropFirst(1))
        } else if token.hasPrefix("=") {
            op = .equal
            body = String(token.dropFirst(1))
        } else {
            op = nil
            body = token
        }

        guard let partial = parsePartialVersion(body) else {
            return nil
        }

        if let op {
            return expandPrimitive(op: op, partial: partial)
        } else {
            return expandXRange(partial)
        }
    }

    private static func expandPrimitive(op: SemverComparator.Operator, partial: PartialVersion) -> [SemverComparator]? {
        guard let major = partial.major else {
            // e.g. `>=*` or `<*`
            switch op {
            case .greaterThanOrEqual, .lessThanOrEqual, .equal:
                return [SemverComparator(op: .greaterThanOrEqual, version: SemverVersion(major: 0, minor: 0, patch: 0))]
            case .greaterThan, .lessThan:
                return [SemverComparator(op: .lessThan, version: SemverVersion(major: 0, minor: 0, patch: 0, prerelease: [.numeric(0)]))]
            }
        }

        if let minor = partial.minor, let patch = partial.patch {
            return [SemverComparator(
                op: op,
                version: SemverVersion(major: major, minor: minor, patch: patch, prerelease: partial.prerelease)
            )]
        }

        switch op {
        case .equal:
            return expandXRange(partial)
        case .greaterThanOrEqual:
            return [SemverComparator(
                op: .greaterThanOrEqual,
                version: SemverVersion(major: major, minor: partial.minor ?? 0, patch: 0)
            )]
        case .greaterThan:
            if let minor = partial.minor {
                return [SemverComparator(op: .greaterThanOrEqual, version: SemverVersion(major: major, minor: minor + 1, patch: 0))]
            }
            return [SemverComparator(op: .greaterThanOrEqual, version: SemverVersion(major: major + 1, minor: 0, patch: 0))]
        case .lessThan:
            return [SemverComparator(
                op: .lessThan,
                version: SemverVersion(major: major, minor: partial.minor ?? 0, patch: 0, prerelease: [.numeric(0)])
            )]
        case .lessThanOrEqual:
            if let minor = partial.minor {
                return [SemverComparator(op: .lessThan, version: SemverVersion(major: major, minor: minor + 1, patch: 0, prerelease: [.numeric(0)]))]
            }
            return [SemverComparator(op: .lessThan, version: SemverVersion(major: major + 1, minor: 0, patch: 0, prerelease: [.numeric(0)]))]
        }
    }

    private static func expandXRange(_ partial: PartialVersion) -> [SemverComparator] {
        guard let major = partial.major else {
            return [SemverComparator(op: .greaterThanOrEqual, version: SemverVersion(major: 0, minor: 0, patch: 0))]
        }
        guard let minor = partial.minor else {
            return [
                SemverComparator(op: .greaterThanOrEqual, version: SemverVersion(major: major, minor: 0, patch: 0)),
                SemverComparator(op: .lessThan, version: SemverVersion(major: major + 1, minor: 0, patch: 0, prerelease: [.numeric(0)])),
            ]
        }
        guard let patch = partial.patch else {
            return [
                SemverComparator(op: .greaterThanOrEqual, version: SemverVersion(major: major, minor: minor, patch: 0)),
                SemverComparator(op: .lessThan, version: SemverVersion(major: major, minor: minor + 1, patch: 0, prerelease: [.numeric(0)])),
            ]
        }
        return [SemverComparator(
            op: .equal,
            version: SemverVersion(major: major, minor: minor, patch: patch, prerelease: partial.prerelease)
        )]
    }

    private static func expandTilde(_ raw: String) -> [SemverComparator]? {
        guard let p = parsePartialVersion(raw) else { return nil }
        guard let major = p.major else {
            return [SemverComparator(op: .greaterThanOrEqual, version: SemverVersion(major: 0, minor: 0, patch: 0))]
        }
        guard let minor = p.minor else {
            return [
                SemverComparator(op: .greaterThanOrEqual, version: SemverVersion(major: major, minor: 0, patch: 0)),
                SemverComparator(op: .lessThan, version: SemverVersion(major: major + 1, minor: 0, patch: 0, prerelease: [.numeric(0)])),
            ]
        }
        let patch = p.patch ?? 0
        return [
            SemverComparator(op: .greaterThanOrEqual, version: SemverVersion(major: major, minor: minor, patch: patch, prerelease: p.prerelease)),
            SemverComparator(op: .lessThan, version: SemverVersion(major: major, minor: minor + 1, patch: 0, prerelease: [.numeric(0)])),
        ]
    }

    private static func expandCaret(_ raw: String) -> [SemverComparator]? {
        guard let p = parsePartialVersion(raw) else { return nil }
        guard let major = p.major else {
            return [SemverComparator(op: .greaterThanOrEqual, version: SemverVersion(major: 0, minor: 0, patch: 0))]
        }
        let minor = p.minor ?? 0
        let patch = p.patch ?? 0
        let lower = SemverVersion(major: major, minor: minor, patch: patch, prerelease: p.prerelease)

        let upper: SemverVersion
        if major > 0 {
            upper = SemverVersion(major: major + 1, minor: 0, patch: 0, prerelease: [.numeric(0)])
        } else if p.minor == nil {
            // ^0 or ^0.x
            upper = SemverVersion(major: 1, minor: 0, patch: 0, prerelease: [.numeric(0)])
        } else if minor > 0 {
            // ^0.2.3 or ^0.2.x
            upper = SemverVersion(major: 0, minor: minor + 1, patch: 0, prerelease: [.numeric(0)])
        } else if p.patch == nil {
            // ^0.0 or ^0.0.x
            upper = SemverVersion(major: 0, minor: 1, patch: 0, prerelease: [.numeric(0)])
        } else {
            // ^0.0.3
            upper = SemverVersion(major: 0, minor: 0, patch: patch + 1, prerelease: [.numeric(0)])
        }

        return [
            SemverComparator(op: .greaterThanOrEqual, version: lower),
            SemverComparator(op: .lessThan, version: upper),
        ]
    }

    private static func parsePartialVersion(_ raw: String) -> PartialVersion? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }

        if let plusIdx = s.firstIndex(of: "+") {
            s = String(s[..<plusIdx])
        }

        var prerelease: [SemverVersion.PrereleaseIdentifier] = []
        if let dashIdx = s.firstIndex(of: "-") {
            let preRaw = String(s[s.index(after: dashIdx)...])
            s = String(s[..<dashIdx])
            guard let parsedPre = SemverVersion.parsePrereleaseIdentifiers(preRaw) else {
                return nil
            }
            prerelease = parsedPre
        }

        let parts = s.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard (1...3).contains(parts.count) else { return nil }

        func isWildcard(_ tok: String) -> Bool {
            tok == "*" || tok == "x" || tok == "X"
        }

        var major: Int?
        var minor: Int?
        var patch: Int?

        if isWildcard(parts[0]) {
            // `*`, `*.x`, `x.x.x`
            if parts.count > 1 && parts[1...].contains(where: { !isWildcard($0) }) {
                return nil
            }
            return PartialVersion(major: nil, minor: nil, patch: nil, prerelease: [])
        }
        guard let m = SemverVersion.parseNonNegativeInt(parts[0]) else { return nil }
        major = m

        if parts.count >= 2 {
            if isWildcard(parts[1]) {
                if parts.count == 3 && !isWildcard(parts[2]) {
                    return nil
                }
                return PartialVersion(major: major, minor: nil, patch: nil, prerelease: [])
            }
            guard let n = SemverVersion.parseNonNegativeInt(parts[1]) else { return nil }
            minor = n
        }

        if parts.count == 3 {
            if isWildcard(parts[2]) {
                return PartialVersion(major: major, minor: minor, patch: nil, prerelease: [])
            }
            guard let p = SemverVersion.parseNonNegativeInt(parts[2]) else { return nil }
            patch = p
        }

        return PartialVersion(major: major, minor: minor, patch: patch, prerelease: prerelease)
    }
}
