import Foundation

/// Parsed contents of `pnpm-workspace.yaml`.
public struct PnpmWorkspaceConfig: Sendable, Equatable {
    public var packages: [String]
    public var onlyBuiltDependencies: [String]

    public init(
        packages: [String] = [],
        onlyBuiltDependencies: [String] = []
    ) {
        self.packages = packages
        self.onlyBuiltDependencies = onlyBuiltDependencies
    }
}

/// Discovered workspace package within a pnpm workspace.
public struct PnpmWorkspacePackage: Sendable, Equatable {
    public let name: String?
    public let version: String?
    public let relativePath: String
    public let directoryURL: URL
    public let dependencies: [String: String]
    public let devDependencies: [String: String]
    public let optionalDependencies: [String: String]
    public let peerDependencies: [String: String]

    public init(
        name: String? = nil,
        version: String? = nil,
        relativePath: String,
        directoryURL: URL,
        dependencies: [String: String] = [:],
        devDependencies: [String: String] = [:],
        optionalDependencies: [String: String] = [:],
        peerDependencies: [String: String] = [:]
    ) {
        self.name = name
        self.version = version
        self.relativePath = relativePath
        self.directoryURL = directoryURL
        self.dependencies = dependencies
        self.devDependencies = devDependencies
        self.optionalDependencies = optionalDependencies
        self.peerDependencies = peerDependencies
    }
}

/// Resolved local workspace link (`link:<relPath>`).
public struct PnpmWorkspaceLinkResolution: Sendable, Equatable {
    public let targetWorkspace: PnpmWorkspacePackage
    public let linkSpecifier: String

    public init(targetWorkspace: PnpmWorkspacePackage, linkSpecifier: String) {
        self.targetWorkspace = targetWorkspace
        self.linkSpecifier = linkSpecifier
    }
}

/// Errors thrown by `PnpmWorkspaceResolver`.
public enum PnpmWorkspaceResolverError: Error, LocalizedError, Sendable, Equatable {
    case invalidWorkspaceYAML(String)
    case sandboxViolation(String)
    case workspaceNotFound(package: String, specifier: String)
    case workspaceVersionMismatch(package: String, specifier: String)

    public var errorDescription: String? {
        switch self {
        case let .invalidWorkspaceYAML(reason):
            return "Invalid pnpm-workspace.yaml: \(reason)"
        case let .sandboxViolation(reason):
            return "Workspace sandbox error: \(reason)"
        case let .workspaceNotFound(package, specifier):
            return "Workspace package '\(package)' matching '\(specifier)' was not found in pnpm workspace."
        case let .workspaceVersionMismatch(package, specifier):
            return "Workspace package '\(package)' does not satisfy '\(specifier)'."
        }
    }
}

/// Parses `pnpm-workspace.yaml`, resolves workspace globs & `!negations`, `workspace:*`/`^`/`~` links,
/// `--filter` selectors, and `-r`/`--recursive` topological ordering.
public enum PnpmWorkspaceResolver: Sendable {
    private struct ManifestSummary: Decodable {
        let name: String?
        let version: String?
        let dependencies: [String: String]?
        let devDependencies: [String: String]?
        let optionalDependencies: [String: String]?
        let peerDependencies: [String: String]?
    }

    // MARK: - Config Parsing

    /// Reads and parses `<rootPath>/pnpm-workspace.yaml` if present.
    public static func parseWorkspaceConfig(at rootPath: String) throws -> PnpmWorkspaceConfig? {
        let yamlURL = URL(fileURLWithPath: rootPath, isDirectory: true)
            .appendingPathComponent("pnpm-workspace.yaml", isDirectory: false)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: yamlURL.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }

        let text = try String(contentsOf: yamlURL, encoding: .utf8)
        let parsed: PnpmYAMLValue
        do {
            parsed = try PnpmLockfileCodec.parseYAML(text)
        } catch {
            throw PnpmWorkspaceResolverError.invalidWorkspaceYAML(error.localizedDescription)
        }

        guard let rootDict = parsed.objectDictionary else {
            throw PnpmWorkspaceResolverError.invalidWorkspaceYAML("Top-level value must be a YAML mapping.")
        }

        var packages: [String] = []
        if let rawPackages = rootDict["packages"] {
            guard let arr = rawPackages.arrayValue else {
                throw PnpmWorkspaceResolverError.invalidWorkspaceYAML("'packages' must be a YAML sequence.")
            }
            packages = arr.compactMap(\.stringValue)
        }

        var onlyBuilt: [String] = []
        if let rawBuilt = rootDict["onlyBuiltDependencies"]?.arrayValue {
            onlyBuilt = rawBuilt.compactMap(\.stringValue)
        }

        return PnpmWorkspaceConfig(packages: packages, onlyBuiltDependencies: onlyBuilt)
    }

    // MARK: - Workspace Discovery

    /// Discovers workspace packages declared in `pnpm-workspace.yaml`, matching globs and `!negations`
    /// via `GlobMatcher` while enforcing `SandboxPolicy`.
    public static func discoverWorkspaces(
        at rootPath: String,
        sandboxRoot: String? = nil
    ) throws -> (config: PnpmWorkspaceConfig?, packages: [PnpmWorkspacePackage]) {
        let effectiveSandboxRoot = sandboxRoot.flatMap { $0.isEmpty ? nil : $0 } ?? rootPath
        let sandbox = SandboxPolicy(sandboxRoot: effectiveSandboxRoot)

        let canonicalRoot: String
        switch sandbox.resolvePath(rootPath, relativeTo: effectiveSandboxRoot) {
        case let .success(safe):
            canonicalRoot = safe
        case let .failure(err):
            throw PnpmWorkspaceResolverError.sandboxViolation(err.localizedDescription)
        }

        guard let config = try parseWorkspaceConfig(at: canonicalRoot) else {
            return (nil, [])
        }

        var includePatterns: [String] = []
        var excludePatterns: [String] = []

        for raw in config.packages {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let isNegation = trimmed.hasPrefix("!")
            var body = isNegation ? String(trimmed.dropFirst()) : trimmed
            body = body.trimmingCharacters(in: .whitespacesAndNewlines)
            while body.hasPrefix("./") {
                body = String(body.dropFirst(2))
            }
            while body.hasSuffix("/") {
                body.removeLast()
            }
            guard !body.isEmpty else { continue }

            if body.hasPrefix("/") || body.contains("\\") || body.split(separator: "/").contains("..") {
                throw PnpmWorkspaceResolverError.sandboxViolation(
                    "Disallowed workspace pattern '\(raw)' escapes workspace root."
                )
            }

            if isNegation {
                excludePatterns.append(body)
            } else {
                includePatterns.append(body)
            }
        }

        guard !includePatterns.isEmpty else {
            return (config, [])
        }

        let candidates = collectCandidatePackageDirs(under: canonicalRoot, sandbox: sandbox)
        var matched: [PnpmWorkspacePackage] = []

        for relDir in candidates {
            let isIncluded = includePatterns.contains { pattern in
                matchesWorkspacePattern(pattern: pattern, relativePath: relDir)
            }
            guard isIncluded else { continue }

            let isExcluded = excludePatterns.contains { pattern in
                matchesWorkspacePattern(pattern: pattern, relativePath: relDir)
                    || matchesWorkspacePattern(pattern: pattern + "/**", relativePath: relDir)
            }
            if isExcluded { continue }

            let wsDirURL = URL(fileURLWithPath: canonicalRoot, isDirectory: true)
                .appendingPathComponent(relDir, isDirectory: true)
            let pkgJSONURL = wsDirURL.appendingPathComponent("package.json", isDirectory: false)
            if let data = try? Data(contentsOf: pkgJSONURL),
               let summary = try? JSONDecoder().decode(ManifestSummary.self, from: data)
            {
                matched.append(PnpmWorkspacePackage(
                    name: summary.name,
                    version: summary.version,
                    relativePath: relDir,
                    directoryURL: wsDirURL,
                    dependencies: summary.dependencies ?? [:],
                    devDependencies: summary.devDependencies ?? [:],
                    optionalDependencies: summary.optionalDependencies ?? [:],
                    peerDependencies: summary.peerDependencies ?? [:]
                ))
            }
        }

        matched.sort { $0.relativePath < $1.relativePath }
        return (config, matched)
    }

    // MARK: - Workspace Dependency Resolution

    /// Resolves a dependency specifier (`workspace:*`, `workspace:^`, `workspace:~`, `workspace:<range>`,
    /// or matching semver) to a local workspace package and its `link:<relPath>` specifier.
    public static func resolveWorkspaceLink(
        packageName: String,
        specifier: String,
        fromImporterRelativePath: String,
        workspaces: [PnpmWorkspacePackage]
    ) throws -> PnpmWorkspaceLinkResolution? {
        let parsed = SemverDependencySpec.parse(specifier)
        let matchingWS = workspaces.first { $0.name == packageName }

        switch parsed {
        case let .workspace(wsSpec):
            guard let target = matchingWS else {
                throw PnpmWorkspaceResolverError.workspaceNotFound(package: packageName, specifier: specifier)
            }
            let targetVer = target.version.flatMap(SemverVersion.parse)
            guard wsSpec.matches(workspaceVersion: targetVer) else {
                throw PnpmWorkspaceResolverError.workspaceVersionMismatch(package: packageName, specifier: specifier)
            }
            let link = linkSpecifier(fromImporterPath: fromImporterRelativePath, toWorkspacePath: target.relativePath)
            return PnpmWorkspaceLinkResolution(targetWorkspace: target, linkSpecifier: link)

        case let .semver(range):
            guard let target = matchingWS,
                  let targetVer = target.version.flatMap(SemverVersion.parse),
                  range.satisfies(targetVer)
            else {
                return nil
            }
            let link = linkSpecifier(fromImporterPath: fromImporterRelativePath, toWorkspacePath: target.relativePath)
            return PnpmWorkspaceLinkResolution(targetWorkspace: target, linkSpecifier: link)

        case .npmAlias, .distTag:
            return nil
        }
    }

    /// Computes a `link:<relPath>` value from an importer path (`""` or `"."` for root) to a workspace path.
    public static func linkSpecifier(fromImporterPath: String, toWorkspacePath: String) -> String {
        let normalizedImporter = (fromImporterPath == "." || fromImporterPath.isEmpty) ? "" : fromImporterPath
        let baseComponents = normalizedImporter.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let targetComponents = toWorkspacePath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

        var common = 0
        while common < baseComponents.count
            && common < targetComponents.count
            && baseComponents[common] == targetComponents[common]
        {
            common += 1
        }
        let ups = Array(repeating: "..", count: baseComponents.count - common)
        let downs = targetComponents[common...]
        let rel = (ups + downs).joined(separator: "/")
        return "link:\(rel.isEmpty ? "." : rel)"
    }

    // MARK: - Topological Ordering & `--filter`

    /// Orders workspaces topologically (dependencies before dependents), breaking ties deterministically by `relativePath`.
    public static func topologicalOrder(workspaces: [PnpmWorkspacePackage]) -> [PnpmWorkspacePackage] {
        guard workspaces.count > 1 else { return workspaces }

        var byName: [String: PnpmWorkspacePackage] = [:]
        var byPath: [String: PnpmWorkspacePackage] = [:]
        for ws in workspaces {
            byPath[ws.relativePath] = ws
            if let name = ws.name, !name.isEmpty {
                byName[name] = ws
            }
        }

        // Edge: dep -> dependent (dep must appear before dependent)
        var dependentsByPath: [String: Set<String>] = [:]
        var inDegree: [String: Int] = [:]
        for ws in workspaces {
            dependentsByPath[ws.relativePath] = []
            inDegree[ws.relativePath] = 0
        }

        for ws in workspaces {
            let allDepNames = Set(ws.dependencies.keys)
                .union(ws.devDependencies.keys)
                .union(ws.optionalDependencies.keys)
                .union(ws.peerDependencies.keys)
            for depName in allDepNames {
                if let depWS = byName[depName], depWS.relativePath != ws.relativePath {
                    if dependentsByPath[depWS.relativePath]?.insert(ws.relativePath).inserted == true {
                        inDegree[ws.relativePath, default: 0] += 1
                    }
                }
            }
        }

        var ready = workspaces.map(\.relativePath).filter { (inDegree[$0] ?? 0) == 0 }.sorted()
        var ordered: [PnpmWorkspacePackage] = []
        var visited = Set<String>()

        while !ready.isEmpty {
            let current = ready.removeFirst()
            if visited.contains(current) { continue }
            visited.insert(current)
            if let ws = byPath[current] {
                ordered.append(ws)
            }
            for dependent in (dependentsByPath[current] ?? []).sorted() {
                inDegree[dependent, default: 0] -= 1
                if (inDegree[dependent] ?? 0) <= 0 && !visited.contains(dependent) {
                    ready.append(dependent)
                    ready.sort()
                }
            }
        }

        // Append any remaining cycle members deterministically.
        for ws in workspaces.sorted(by: { $0.relativePath < $1.relativePath }) where !visited.contains(ws.relativePath) {
            ordered.append(ws)
        }
        return ordered
    }

    /// Filters workspaces using pnpm `--filter` / `-F` selector syntax (exact name, glob, `./path`,
    /// `pkg...` dependencies, `...pkg` dependents, `pkg^...`, `...^pkg`, and `!negation`).
    public static func filterWorkspaces(
        _ workspaces: [PnpmWorkspacePackage],
        filter: String,
        rootPath: String = ""
    ) -> [PnpmWorkspacePackage] {
        let rawSelectors = filter
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !rawSelectors.isEmpty else { return workspaces }

        var byName: [String: PnpmWorkspacePackage] = [:]
        var depsOf: [String: Set<String>] = [:]
        var dependentsOf: [String: Set<String>] = [:]
        for ws in workspaces {
            if let name = ws.name, !name.isEmpty {
                byName[name] = ws
            }
            depsOf[ws.relativePath] = []
            dependentsOf[ws.relativePath] = []
        }

        for ws in workspaces {
            let allDeps = Set(ws.dependencies.keys)
                .union(ws.devDependencies.keys)
                .union(ws.optionalDependencies.keys)
                .union(ws.peerDependencies.keys)
            for depName in allDeps {
                if let depWS = byName[depName], depWS.relativePath != ws.relativePath {
                    depsOf[ws.relativePath, default: []].insert(depWS.relativePath)
                    dependentsOf[depWS.relativePath, default: []].insert(ws.relativePath)
                }
            }
        }

        var positiveSelectors: [String] = []
        var negativeSelectors: [String] = []
        for sel in rawSelectors {
            if sel.hasPrefix("!") {
                let inner = String(sel.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
                if !inner.isEmpty { negativeSelectors.append(inner) }
            } else {
                positiveSelectors.append(sel)
            }
        }

        var selectedPaths: Set<String> = positiveSelectors.isEmpty
            ? Set(workspaces.map(\.relativePath))
            : []

        for sel in positiveSelectors {
            selectedPaths.formUnion(evaluateFilterSelector(
                sel,
                workspaces: workspaces,
                depsOf: depsOf,
                dependentsOf: dependentsOf
            ))
        }

        for neg in negativeSelectors {
            let excluded = evaluateFilterSelector(
                neg,
                workspaces: workspaces,
                depsOf: depsOf,
                dependentsOf: dependentsOf
            )
            selectedPaths.subtract(excluded)
        }

        let filtered = workspaces.filter { selectedPaths.contains($0.relativePath) }
        return topologicalOrder(workspaces: filtered)
    }

    // MARK: - Private Helpers

    private static func evaluateFilterSelector(
        _ selector: String,
        workspaces: [PnpmWorkspacePackage],
        depsOf: [String: Set<String>],
        dependentsOf: [String: Set<String>]
    ) -> Set<String> {
        var includeDeps = false
        var includeDependents = false
        var excludeSelf = false
        var core = selector

        if core.hasSuffix("^...") {
            includeDeps = true
            excludeSelf = true
            core = String(core.dropLast(4))
        } else if core.hasSuffix("...") {
            includeDeps = true
            core = String(core.dropLast(3))
        }

        if core.hasPrefix("...^") {
            includeDependents = true
            excludeSelf = true
            core = String(core.dropFirst(4))
        } else if core.hasPrefix("...") {
            includeDependents = true
            core = String(core.dropFirst(3))
        }

        var cleanCore = core.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleanCore.hasPrefix("./") {
            cleanCore = String(cleanCore.dropFirst(2))
        }
        while cleanCore.hasSuffix("/") {
            cleanCore.removeLast()
        }

        let isPathPattern = selector.contains("./") || cleanCore.contains("/") && !cleanCore.hasPrefix("@")
        var seeds = Set<String>()
        for ws in workspaces {
            if isPathPattern {
                if matchesWorkspacePattern(pattern: cleanCore, relativePath: ws.relativePath) {
                    seeds.insert(ws.relativePath)
                }
            } else {
                if let name = ws.name, GlobMatcher.matches(pattern: cleanCore, path: name) {
                    seeds.insert(ws.relativePath)
                } else if GlobMatcher.matches(pattern: cleanCore, path: ws.relativePath) {
                    seeds.insert(ws.relativePath)
                }
            }
        }

        var result = excludeSelf ? Set<String>() : seeds
        if includeDeps {
            var queue = Array(seeds)
            var seen = Set<String>()
            while !queue.isEmpty {
                let curr = queue.removeFirst()
                if !seen.insert(curr).inserted { continue }
                for dep in depsOf[curr] ?? [] {
                    result.insert(dep)
                    queue.append(dep)
                }
            }
        }
        if includeDependents {
            var queue = Array(seeds)
            var seen = Set<String>()
            while !queue.isEmpty {
                let curr = queue.removeFirst()
                if !seen.insert(curr).inserted { continue }
                for dependent in dependentsOf[curr] ?? [] {
                    result.insert(dependent)
                    queue.append(dependent)
                }
            }
        }
        return result
    }

    private static func matchesWorkspacePattern(pattern: String, relativePath: String) -> Bool {
        if GlobMatcher.matches(pattern: pattern, path: relativePath) {
            return true
        }
        if pattern.hasSuffix("/**") {
            let prefix = String(pattern.dropLast(3))
            if relativePath == prefix || relativePath.hasPrefix(prefix + "/") {
                return true
            }
        }
        return false
    }

    private static func collectCandidatePackageDirs(
        under canonicalRoot: String,
        sandbox: SandboxPolicy
    ) -> [String] {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: canonicalRoot, isDirectory: true)
        let repoSandbox = SandboxPolicy(sandboxRoot: canonicalRoot)
        var results: [String] = []
        let ignoredDirs: Set<String> = ["node_modules", ".git", ".pnpm-store", "VibeArborInternal.noindex"]

        func walk(dirURL: URL, relPrefix: String, depth: Int) {
            guard depth <= 6 else { return }
            guard let children = try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else {
                return
            }

            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = child.lastPathComponent
                if ignoredDirs.contains(name) { continue }

                let relPath = relPrefix.isEmpty ? name : "\(relPrefix)/\(name)"
                guard case let .success(resolvedChild) = sandbox.resolvePath(relPath, relativeTo: canonicalRoot),
                      case let .success(repoResolvedChild) = repoSandbox.resolvePath(relPath, relativeTo: canonicalRoot),
                      resolvedChild == repoResolvedChild
                else {
                    continue
                }

                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: resolvedChild, isDirectory: &isDir), isDir.boolValue else {
                    continue
                }

                let pkgJSONPath = (resolvedChild as NSString).appendingPathComponent("package.json")
                var isPkgDir: ObjCBool = false
                if fm.fileExists(atPath: pkgJSONPath, isDirectory: &isPkgDir), !isPkgDir.boolValue {
                    results.append(relPath)
                }

                walk(dirURL: URL(fileURLWithPath: resolvedChild, isDirectory: true), relPrefix: relPath, depth: depth + 1)
            }
        }

        walk(dirURL: rootURL, relPrefix: "", depth: 0)
        return results
    }
}
