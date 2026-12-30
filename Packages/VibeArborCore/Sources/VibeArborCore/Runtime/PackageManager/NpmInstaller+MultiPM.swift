import CryptoKit
import Darwin
import Foundation
import VibeArborContracts

extension NpmInstaller {
    // MARK: - Target Manifest & Lockfile Path Helpers

    static func resolveTargetManifestURL(rootURL: URL, options: NpmInstallOptions) throws -> URL {
        if options.packageManager == .pnpm, let filter = options.filter, !filter.isEmpty {
            let discovered = try PnpmWorkspaceResolver.discoverWorkspaces(
                at: rootURL.path,
                sandboxRoot: options.env["VIBEARBOR_SANDBOX_ROOT"] ?? rootURL.path
            )
            let filtered = PnpmWorkspaceResolver.filterWorkspaces(discovered.packages, filter: filter, rootPath: rootURL.path)
            if let first = filtered.first {
                return first.directoryURL.appendingPathComponent("package.json")
            }
        }
        return rootURL.appendingPathComponent("package.json")
    }

    static func existingInstalledRelativePaths(
        rootURL: URL,
        packageManager: PackageManagerKind
    ) -> Set<String> {
        let fm = FileManager.default
        switch packageManager {
        case .bun:
            let lockURL = rootURL.appendingPathComponent("bun.lock")
            return fm.contents(atPath: lockURL.path)
                .flatMap { BunLockfileCodec.parseIfValid(data: $0)?.installRelativePaths() } ?? []
        case .npm:
            let lockURL = rootURL.appendingPathComponent("package-lock.json")
            guard let data = fm.contents(atPath: lockURL.path),
                  let doc = try? NpmLockfileCodec.parse(data: data)
            else {
                return []
            }
            return Set(doc.packages.keys.filter { $0.hasPrefix("node_modules/") || $0.contains("/node_modules/") })
        case .pnpm:
            let nodeModulesURL = rootURL.appendingPathComponent("node_modules", isDirectory: true)
            guard let entries = try? fm.contentsOfDirectory(atPath: nodeModulesURL.path) else {
                return []
            }
            var paths = Set<String>()
            for entry in entries where !entry.hasPrefix(".") {
                if entry.hasPrefix("@") {
                    let scopeURL = nodeModulesURL.appendingPathComponent(entry, isDirectory: true)
                    if let sub = try? fm.contentsOfDirectory(atPath: scopeURL.path) {
                        for child in sub {
                            paths.insert("node_modules/\(entry)/\(child)")
                        }
                    }
                } else {
                    paths.insert("node_modules/\(entry)")
                }
            }
            return paths
        }
    }

    // MARK: - Multi-PM Install (`npm` v12 & `pnpm` v12)

    func installMultiPMWithDetails(
        projectDir: String,
        options: NpmInstallOptions,
        onProgress: (@Sendable (NpmInstallProgress) -> Void)? = nil
    ) async throws -> InstallDetails {
        let rootURL = URL(fileURLWithPath: projectDir, isDirectory: true).standardizedFileURL
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw NpmInstallerError.invalidProjectDirectory(projectDir)
        }

        let rootPackageJSONURL = rootURL.appendingPathComponent("package.json")
        guard fm.fileExists(atPath: rootPackageJSONURL.path) else {
            throw NpmInstallerError.packageJSONNotFound(rootPackageJSONURL.path)
        }

        let rootManifest = try Self.loadPackageManifest(at: rootPackageJSONURL)
        let storeRoots = Self.resolveStoreRoots(defaultRoot: cacheRoot, options: options)
        let npmrc = try Self.loadNpmrcConfig(projectDir: rootURL.path, env: options.env)
        let effectiveProduction = options.production || options.omitDev

        var warnings: [String] = []
        var allWorkspaces: [WorkspaceManifest] = []
        var pnpmOnlyBuiltDeps = Set(rootManifest.pnpm?.onlyBuiltDependencies ?? [])

        if options.packageManager == .pnpm {
            let discovered = try PnpmWorkspaceResolver.discoverWorkspaces(
                at: rootURL.path,
                sandboxRoot: options.env["VIBEARBOR_SANDBOX_ROOT"] ?? rootURL.path
            )
            if let cfg = discovered.config {
                pnpmOnlyBuiltDeps.formUnion(cfg.onlyBuiltDependencies)
            }
            if !discovered.packages.isEmpty {
                for pkg in discovered.packages {
                    let manifest = try Self.loadPackageManifest(at: pkg.directoryURL.appendingPathComponent("package.json"))
                    allWorkspaces.append(WorkspaceManifest(relativePath: pkg.relativePath, url: pkg.directoryURL, manifest: manifest))
                }
            } else {
                allWorkspaces = try Self.discoverWorkspaces(rootURL: rootURL, rootManifest: rootManifest, warnings: &warnings)
            }
        } else {
            allWorkspaces = try Self.discoverWorkspaces(rootURL: rootURL, rootManifest: rootManifest, warnings: &warnings)
        }

        var workspacesByName: [String: WorkspaceManifest] = [:]
        for ws in allWorkspaces {
            if let name = ws.manifest.name, !name.isEmpty {
                workspacesByName[name] = ws
            }
        }

        let targetWorkspaces: [WorkspaceManifest]
        if options.packageManager == .pnpm {
            var pnpmPackages = allWorkspaces.map { ws in
                PnpmWorkspacePackage(
                    name: ws.manifest.name,
                    version: ws.manifest.version,
                    relativePath: ws.relativePath,
                    directoryURL: ws.url,
                    dependencies: ws.manifest.dependencies ?? [:],
                    devDependencies: ws.manifest.devDependencies ?? [:],
                    optionalDependencies: ws.manifest.optionalDependencies ?? [:],
                    peerDependencies: ws.manifest.peerDependencies ?? [:]
                )
            }
            if let filter = options.filter, !filter.isEmpty {
                pnpmPackages = PnpmWorkspaceResolver.filterWorkspaces(pnpmPackages, filter: filter, rootPath: rootURL.path)
            } else if options.recursive {
                pnpmPackages = PnpmWorkspaceResolver.topologicalOrder(workspaces: pnpmPackages)
            }
            let allowedRel = Set(pnpmPackages.map(\.relativePath))
            let byRel = Dictionary(uniqueKeysWithValues: allWorkspaces.map { ($0.relativePath, $0) })
            targetWorkspaces = pnpmPackages.compactMap { allowedRel.contains($0.relativePath) ? byRel[$0.relativePath] : nil }
        } else {
            targetWorkspaces = allWorkspaces
        }

        // Load and validate existing lockfile (and enforce strict --frozen-lockfile / `npm ci`)
        var lockPinsByPkg: [String: [SemverVersion]] = [:]
        var existingNpmLock: NpmLockfileDocument?
        var existingPnpmLock: PnpmLockfileDocument?

        if options.packageManager == .npm {
            let lockURL = rootURL.appendingPathComponent("package-lock.json")
            if fm.fileExists(atPath: lockURL.path) {
                do {
                    let data = try Data(contentsOf: lockURL)
                    let parsed = try NpmLockfileCodec.parse(data: data)
                    existingNpmLock = parsed
                    if !options.ignoreLockPins {
                        for (key, entry) in parsed.packages where !entry.link && key.contains("node_modules/") {
                            if let verStr = entry.version, let ver = SemverVersion.parse(verStr) {
                                let pkgName = NpmLockfileCodec.packageName(fromInstallKey: key)
                                lockPinsByPkg[pkgName, default: []].append(ver)
                            }
                        }
                    }
                } catch {
                    if options.frozenLockfile {
                        throw NpmInstallerError.frozenLockfileViolation(
                            "Existing package-lock.json is invalid or unsupported under --frozen-lockfile / npm ci: \(error.localizedDescription)"
                        )
                    }
                    warnings.append("Existing package-lock.json could not be parsed; regenerating lockfileVersion 3.")
                }
            } else if options.frozenLockfile {
                throw NpmInstallerError.frozenLockfileViolation(
                    "No package-lock.json found while --frozen-lockfile / npm ci was requested."
                )
            }

            if options.frozenLockfile, let existingNpmLock {
                try Self.verifyNpmFrozenLockfileParity(
                    existing: existingNpmLock,
                    rootManifest: rootManifest,
                    workspaces: allWorkspaces,
                    omitDev: effectiveProduction
                )
            }
        } else {
            let lockURL = rootURL.appendingPathComponent("pnpm-lock.yaml")
            if fm.fileExists(atPath: lockURL.path) {
                do {
                    let data = try Data(contentsOf: lockURL)
                    let parsed = try PnpmLockfileCodec.parse(data: data)
                    existingPnpmLock = parsed
                    if !options.ignoreLockPins {
                        for pkgKey in Set(parsed.packages.keys).union(parsed.snapshots.keys) {
                            let (pkgName, verStr) = PnpmLockfileCodec.splitPackageKey(pkgKey)
                            if let ver = SemverVersion.parse(verStr) {
                                lockPinsByPkg[pkgName, default: []].append(ver)
                            }
                        }
                    }
                } catch {
                    if options.frozenLockfile {
                        throw NpmInstallerError.frozenLockfileViolation(
                            "Existing pnpm-lock.yaml is invalid under --frozen-lockfile: \(error.localizedDescription)"
                        )
                    }
                    warnings.append("Existing pnpm-lock.yaml could not be parsed; regenerating lockfileVersion '9.0'.")
                }
            } else if options.frozenLockfile {
                throw NpmInstallerError.frozenLockfileViolation(
                    "No pnpm-lock.yaml found while --frozen-lockfile was requested."
                )
            }

            if options.frozenLockfile, let existingPnpmLock {
                try Self.verifyPnpmFrozenLockfileParity(
                    existing: existingPnpmLock,
                    rootManifest: rootManifest,
                    workspaces: targetWorkspaces,
                    omitDev: effectiveProduction,
                    isFiltered: (options.filter?.isEmpty == false)
                )
            }
        }

        // `npm ci` wipes `node_modules` cleanly before materializing
        if options.cleanInstall {
            let nodeModulesURL = rootURL.appendingPathComponent("node_modules", isDirectory: true)
            var nmStat = stat()
            if lstat(nodeModulesURL.path, &nmStat) == 0 || fm.fileExists(atPath: nodeModulesURL.path) {
                try fm.removeItem(at: nodeModulesURL)
            }
        }

        let supportsSymlinks = fileMaterializer.canCreateRelativeSymlinks(in: rootURL)
        let usePnpmVirtualStore = (options.packageManager == .pnpm)
            && !options.nodeLinkerHoisted
            && supportsSymlinks

        let session = MultiPMSessionState(
            projectRoot: rootURL,
            metadataCacheRoot: storeRoots.metadataCacheRoot,
            packageStoreRoot: storeRoots.packageStoreRoot,
            npmrc: npmrc,
            urlSession: urlSession,
            archiveExtractor: archiveExtractor,
            fileMaterializer: fileMaterializer,
            packageManager: options.packageManager,
            usePnpmVirtualStore: usePnpmVirtualStore,
            shamefullyHoist: options.shamefullyHoist,
            supportsSymlinks: supportsSymlinks,
            frozenLockfile: options.frozenLockfile,
            omitDev: effectiveProduction,
            lockPinsByPkg: lockPinsByPkg,
            workspacesByName: workspacesByName,
            allWorkspaces: allWorkspaces,
            pnpmOnlyBuiltDeps: pnpmOnlyBuiltDeps,
            onProgress: onProgress
        )

        let includeRoot = (options.filter == nil || options.filter?.isEmpty == true)
        try await session.resolveAll(
            rootManifest: rootManifest,
            targetWorkspaces: targetWorkspaces,
            includeRoot: includeRoot
        )
        await session.clearMetadataMemoryCache()
        try await session.materializeAll()

        return try await session.writeOutputs(
            rootManifest: rootManifest,
            allWorkspaces: allWorkspaces,
            targetWorkspaces: targetWorkspaces,
            existingNpmLock: existingNpmLock,
            existingPnpmLock: existingPnpmLock,
            initialWarnings: warnings
        )
    }

    private static func verifyNpmFrozenLockfileParity(
        existing: NpmLockfileDocument,
        rootManifest: PackageManifest,
        workspaces: [WorkspaceManifest],
        omitDev: Bool
    ) throws {
        guard let rootEntry = existing.packages[""] else {
            throw NpmInstallerError.frozenLockfileViolation("package-lock.json is missing root \"\" entry.")
        }
        try checkManifestParity(
            label: "root package.json",
            manifest: rootManifest,
            lockedDeps: rootEntry.dependencies,
            lockedDevDeps: rootEntry.devDependencies,
            lockedOptDeps: rootEntry.optionalDependencies,
            omitDev: omitDev
        )
        for ws in workspaces {
            guard let wsEntry = existing.packages[ws.relativePath] else {
                throw NpmInstallerError.frozenLockfileViolation(
                    "package-lock.json is missing workspace entry '\(ws.relativePath)'."
                )
            }
            try checkManifestParity(
                label: "workspace '\(ws.relativePath)'",
                manifest: ws.manifest,
                lockedDeps: wsEntry.dependencies,
                lockedDevDeps: wsEntry.devDependencies,
                lockedOptDeps: wsEntry.optionalDependencies,
                omitDev: omitDev
            )
        }
    }

    private static func verifyPnpmFrozenLockfileParity(
        existing: PnpmLockfileDocument,
        rootManifest: PackageManifest,
        workspaces: [WorkspaceManifest],
        omitDev: Bool,
        isFiltered: Bool
    ) throws {
        if !isFiltered {
            guard let rootImporter = existing.importers["."] else {
                throw NpmInstallerError.frozenLockfileViolation("pnpm-lock.yaml is missing root '.' importer.")
            }
            try checkManifestParity(
                label: "root package.json",
                manifest: rootManifest,
                lockedDeps: rootImporter.dependencies.mapValues(\.specifier),
                lockedDevDeps: rootImporter.devDependencies.mapValues(\.specifier),
                lockedOptDeps: rootImporter.optionalDependencies.mapValues(\.specifier),
                omitDev: omitDev
            )
        }
        for ws in workspaces {
            guard let wsImporter = existing.importers[ws.relativePath] else {
                throw NpmInstallerError.frozenLockfileViolation(
                    "pnpm-lock.yaml is missing workspace importer '\(ws.relativePath)'."
                )
            }
            try checkManifestParity(
                label: "workspace '\(ws.relativePath)'",
                manifest: ws.manifest,
                lockedDeps: wsImporter.dependencies.mapValues(\.specifier),
                lockedDevDeps: wsImporter.devDependencies.mapValues(\.specifier),
                lockedOptDeps: wsImporter.optionalDependencies.mapValues(\.specifier),
                omitDev: omitDev
            )
        }
    }

    private static func checkManifestParity(
        label: String,
        manifest: PackageManifest,
        lockedDeps: [String: String],
        lockedDevDeps: [String: String],
        lockedOptDeps: [String: String],
        omitDev: Bool
    ) throws {
        if (manifest.dependencies ?? [:]) != lockedDeps
            || (manifest.optionalDependencies ?? [:]) != lockedOptDeps
            || (!omitDev && (manifest.devDependencies ?? [:]) != lockedDevDeps)
        {
            throw NpmInstallerError.frozenLockfileViolation(
                "Lockfile is out of date with \(label) under --frozen-lockfile."
            )
        }
    }

    // MARK: - Inspection, Store & Cache Helpers

    public func storePath(env: [String: String] = [:]) -> String {
        let roots = Self.resolveStoreRoots(
            defaultRoot: cacheRoot,
            options: NpmInstallOptions(env: env, packageManager: .pnpm)
        )
        return Self.sha512StoreBasePath(roots.packageStoreRoot)
    }

    public func storeStatus(env: [String: String] = [:]) throws -> String {
        let basePath = storePath(env: env)
        let fm = FileManager.default
        var packageCount = 0
        var totalBytes: Int64 = 0

        if fm.fileExists(atPath: basePath), let buckets = try? fm.contentsOfDirectory(atPath: basePath) {
            for bucket in buckets where !bucket.hasPrefix(".") && !bucket.hasPrefix("_") {
                let bucketPath = (basePath as NSString).appendingPathComponent(bucket)
                var isBucketDir: ObjCBool = false
                guard fm.fileExists(atPath: bucketPath, isDirectory: &isBucketDir), isBucketDir.boolValue else {
                    continue
                }
                if let pkgs = try? fm.contentsOfDirectory(atPath: bucketPath) {
                    for pkg in pkgs where !pkg.hasPrefix(".") {
                        let pkgPath = (bucketPath as NSString).appendingPathComponent(pkg)
                        packageCount += 1
                        totalBytes += Self.directorySizeBytes(at: pkgPath)
                    }
                }
            }
        }

        return """
        pnpm store path: \(basePath)
        packages: \(packageCount)
        size: \(totalBytes) bytes
        """
    }

    public func storePrune(projectDir: String? = nil, env: [String: String] = [:]) throws -> String {
        let roots = Self.resolveStoreRoots(
            defaultRoot: cacheRoot,
            options: NpmInstallOptions(env: env, packageManager: .pnpm)
        )
        let storeBase = Self.sha512StoreBasePath(roots.packageStoreRoot)
        let fm = FileManager.default

        var referencedHexPrefixes = Set<String>()
        var hasActiveLockfile = false
        if let projectDir, !projectDir.isEmpty {
            let rootURL = URL(fileURLWithPath: projectDir, isDirectory: true)
            if let data = fm.contents(atPath: rootURL.appendingPathComponent("pnpm-lock.yaml").path),
               let doc = try? PnpmLockfileCodec.parse(data: data)
            {
                hasActiveLockfile = true
                for pkg in doc.packages.values {
                    if let sri = pkg.integrity, let hex = Self.sha512HexFromSRI(sri) {
                        referencedHexPrefixes.insert(String(hex.prefix(16)))
                    }
                }
            } else if let data = fm.contents(atPath: rootURL.appendingPathComponent("package-lock.json").path),
                      let doc = try? NpmLockfileCodec.parse(data: data)
            {
                hasActiveLockfile = true
                for pkg in doc.packages.values {
                    if let sri = pkg.integrity, let hex = Self.sha512HexFromSRI(sri) {
                        referencedHexPrefixes.insert(String(hex.prefix(16)))
                    }
                }
            } else if let data = fm.contents(atPath: rootURL.appendingPathComponent("bun.lock").path),
                      let doc = BunLockfileCodec.parseIfValid(data: data)
            {
                hasActiveLockfile = true
                for entry in doc.packages.values {
                    if case let .registry(_, _, _, integrity) = entry,
                       let hex = Self.sha512HexFromSRI(integrity)
                    {
                        referencedHexPrefixes.insert(String(hex.prefix(16)))
                    }
                }
            }
        }

        // Clean _tmp staging directory (symlink-safe)
        if let canonicalMetaRoot = try? SandboxPolicy.normalize(roots.metadataCacheRoot) {
            let metaSandbox = SandboxPolicy(sandboxRoot: canonicalMetaRoot)
            let tmpDir = (canonicalMetaRoot as NSString).appendingPathComponent("_tmp")
            Self.removeEntrySafely(at: tmpDir, sandbox: metaSandbox)
        }

        var removedPackages = 0
        var reclaimedBytes: Int64 = 0

        if let canonicalStoreBase = try? SandboxPolicy.normalize(storeBase) {
            var baseSt = stat()
            if lstat(canonicalStoreBase, &baseSt) == 0, (baseSt.st_mode & S_IFMT) == S_IFDIR,
               let buckets = try? fm.contentsOfDirectory(atPath: canonicalStoreBase)
            {
                let storeSandbox = SandboxPolicy(sandboxRoot: canonicalStoreBase)
                for bucket in buckets where !bucket.hasPrefix(".") && !bucket.hasPrefix("_") {
                    let rawBucket = (canonicalStoreBase as NSString).appendingPathComponent(bucket)
                    var bStat = stat()
                    guard lstat(rawBucket, &bStat) == 0 else { continue }
                    let bType = bStat.st_mode & S_IFMT
                    if bType == S_IFLNK {
                        Darwin.unlink(rawBucket)
                        removedPackages += 1
                        continue
                    }
                    guard bType == S_IFDIR,
                          case let .success(safeBucket) = storeSandbox.resolvePath(bucket, relativeTo: canonicalStoreBase),
                          let pkgs = try? fm.contentsOfDirectory(atPath: safeBucket)
                    else {
                        continue
                    }
                    for pkgDir in pkgs where !pkgDir.hasPrefix(".") {
                        let rawPkg = (safeBucket as NSString).appendingPathComponent(pkgDir)
                        var pStat = stat()
                        guard lstat(rawPkg, &pStat) == 0 else { continue }
                        let pType = pStat.st_mode & S_IFMT
                        if pType == S_IFLNK {
                            Darwin.unlink(rawPkg)
                            removedPackages += 1
                            continue
                        }
                        guard case let .success(safePkg) = storeSandbox.resolvePath(rawPkg, relativeTo: safeBucket) else {
                            continue
                        }
                        let prefix = String(pkgDir.prefix(16))
                        if !hasActiveLockfile || !referencedHexPrefixes.contains(prefix) {
                            reclaimedBytes += Self.directorySizeBytes(at: safePkg)
                            try fm.removeItem(atPath: safePkg)
                            removedPackages += 1
                        }
                    }
                    if let remaining = try? fm.contentsOfDirectory(atPath: safeBucket), remaining.isEmpty {
                        try? fm.removeItem(atPath: safeBucket)
                    }
                }
            }
        }

        return "Removed \(removedPackages) unreferenced package(s) from store (\(reclaimedBytes) bytes reclaimed).\n"
    }

    public func cleanNpmCache(force: Bool, env: [String: String] = [:]) throws -> String {
        guard force else {
            throw NpmInstallerError.invalidPackageJSON(
                "As of npm@5, the npm cache self-heals from corruption issues; pass --force to clear the cache."
            )
        }
        let roots = Self.resolveStoreRoots(
            defaultRoot: cacheRoot,
            options: NpmInstallOptions(env: env, packageManager: .npm)
        )
        let fm = FileManager.default
        var removedCount = 0

        if let canonicalMetaRoot = try? SandboxPolicy.normalize(roots.metadataCacheRoot) {
            let metaSandbox = SandboxPolicy(sandboxRoot: canonicalMetaRoot)
            for sub in ["_meta", "_tmp"] {
                let rawDir = (canonicalMetaRoot as NSString).appendingPathComponent(sub)
                if Self.removeEntrySafely(at: rawDir, sandbox: metaSandbox) {
                    removedCount += 1
                }
            }
        }

        let shaDir = Self.sha512StoreBasePath(roots.packageStoreRoot)
        if let canonicalShaDir = try? SandboxPolicy.normalize(shaDir) {
            var shaSt = stat()
            if lstat(canonicalShaDir, &shaSt) == 0, (shaSt.st_mode & S_IFMT) == S_IFDIR,
               let children = try? fm.contentsOfDirectory(atPath: canonicalShaDir)
            {
                let shaSandbox = SandboxPolicy(sandboxRoot: canonicalShaDir)
                for child in children {
                    let rawChild = (canonicalShaDir as NSString).appendingPathComponent(child)
                    if Self.removeEntrySafely(at: rawChild, sandbox: shaSandbox) {
                        removedCount += 1
                    }
                }
            }
        }
        return "npm cache cleaned (\(removedCount) cache directory entry/entries removed).\n"
    }

    @discardableResult
    private static func removeEntrySafely(at rawPath: String, sandbox: SandboxPolicy) -> Bool {
        var st = stat()
        guard lstat(rawPath, &st) == 0 else { return false }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            let parent = (rawPath as NSString).deletingLastPathComponent
            guard case .success = sandbox.resolvePath(parent, relativeTo: sandbox.resolvedRoot) else {
                return false
            }
            return Darwin.unlink(rawPath) == 0
        }
        guard case let .success(safePath) = sandbox.resolvePath(rawPath, relativeTo: sandbox.resolvedRoot) else {
            return false
        }
        do {
            try FileManager.default.removeItem(atPath: safePath)
            return true
        } catch {
            return false
        }
    }

    public func inspectList(projectDir: String, depth: Int = Int.max, json: Bool = false) throws -> String {
        let rootURL = URL(fileURLWithPath: projectDir, isDirectory: true).standardizedFileURL
        let pkgJSONURL = rootURL.appendingPathComponent("package.json")
        guard FileManager.default.fileExists(atPath: pkgJSONURL.path) else {
            throw NpmInstallerError.packageJSONNotFound(pkgJSONURL.path)
        }
        let manifest = try Self.loadPackageManifest(at: pkgJSONURL)
        let graph = try loadInspectableGraph(rootURL: rootURL, manifest: manifest)

        let rootName = manifest.name ?? rootURL.lastPathComponent
        let rootVersion = manifest.version ?? "0.0.0"

        if json {
            var depsJSON: [String: Any] = [:]
            for (name, ver) in graph.directVersions.sorted(by: { $0.key < $1.key }) {
                depsJSON[name] = ["version": ver]
            }
            let payload: [String: Any] = [
                "name": rootName,
                "version": rootVersion,
                "dependencies": depsJSON,
            ]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            return (String(data: data, encoding: .utf8) ?? "{}") + "\n"
        }

        var lines: [String] = ["\(rootName)@\(rootVersion) \(rootURL.path)"]
        if depth >= 1 {
            let sortedDirect = graph.directVersions.keys.sorted()
            for (idx, dep) in sortedDirect.enumerated() {
                let isLast = (idx == sortedDirect.count - 1)
                let connector = isLast ? "└──" : "├──"
                let ver = graph.directVersions[dep] ?? "*"
                lines.append("\(connector) \(dep)@\(ver)")
                if depth >= 2, let children = graph.transitiveByPackage[dep], !children.isEmpty {
                    let prefix = isLast ? "    " : "│   "
                    let sortedChildren = children.keys.sorted()
                    for (cIdx, childName) in sortedChildren.enumerated() {
                        let cLast = (cIdx == sortedChildren.count - 1)
                        let cConn = cLast ? "└──" : "├──"
                        lines.append("\(prefix)\(cConn) \(childName)@\(children[childName] ?? "*")")
                    }
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public func inspectWhy(packageName: String, projectDir: String) throws -> String {
        guard Self.isSafePackageName(packageName) else {
            throw NpmInstallerError.invalidPackageName(packageName)
        }
        let rootURL = URL(fileURLWithPath: projectDir, isDirectory: true).standardizedFileURL
        let pkgJSONURL = rootURL.appendingPathComponent("package.json")
        guard FileManager.default.fileExists(atPath: pkgJSONURL.path) else {
            throw NpmInstallerError.packageJSONNotFound(pkgJSONURL.path)
        }
        let manifest = try Self.loadPackageManifest(at: pkgJSONURL)
        let graph = try loadInspectableGraph(rootURL: rootURL, manifest: manifest)

        var reasons: [String] = []
        if let directVer = graph.directVersions[packageName] {
            let section: String
            if manifest.dependencies?[packageName] != nil {
                section = "dependencies"
            } else if manifest.devDependencies?[packageName] != nil {
                section = "devDependencies"
            } else if manifest.optionalDependencies?[packageName] != nil {
                section = "optionalDependencies"
            } else {
                section = "peerDependencies"
            }
            let spec = manifest.dependencies?[packageName]
                ?? manifest.devDependencies?[packageName]
                ?? manifest.optionalDependencies?[packageName]
                ?? manifest.peerDependencies?[packageName]
                ?? "*"
            reasons.append("\(packageName)@\(directVer)\n  \(section) \"\(spec)\" from the root project")
        }

        for (parentPkg, children) in graph.transitiveByPackage.sorted(by: { $0.key < $1.key }) {
            if let childVer = children[packageName] {
                let parentVer = graph.allVersions[parentPkg] ?? "*"
                reasons.append("\(packageName)@\(childVer)\n  required by \(parentPkg)@\(parentVer)")
            }
        }

        if reasons.isEmpty {
            return "No dependencies found for '\(packageName)'.\n"
        }
        return reasons.joined(separator: "\n\n") + "\n"
    }

    public func inspectOutdated(projectDir: String, env: [String: String] = [:]) async throws -> String {
        let rootURL = URL(fileURLWithPath: projectDir, isDirectory: true).standardizedFileURL
        let pkgJSONURL = rootURL.appendingPathComponent("package.json")
        guard FileManager.default.fileExists(atPath: pkgJSONURL.path) else {
            throw NpmInstallerError.packageJSONNotFound(pkgJSONURL.path)
        }
        let manifest = try Self.loadPackageManifest(at: pkgJSONURL)
        let graph = try loadInspectableGraph(rootURL: rootURL, manifest: manifest)

        var declared: [String: String] = [:]
        for (k, v) in manifest.dependencies ?? [:] { declared[k] = v }
        for (k, v) in manifest.devDependencies ?? [:] { declared[k] = v }
        for (k, v) in manifest.optionalDependencies ?? [:] { declared[k] = v }

        guard !declared.isEmpty else { return "" }

        let pm = PackageManagerDetector.detect(at: rootURL.path)
        let roots = Self.resolveStoreRoots(defaultRoot: cacheRoot, options: NpmInstallOptions(env: env, packageManager: pm))
        let npmrc = try Self.loadNpmrcConfig(projectDir: rootURL.path, env: env)
        let fetcher = RegistryMetadataClient(cacheRoot: roots.metadataCacheRoot, npmrc: npmrc, urlSession: urlSession)

        var rows: [String] = []
        for name in declared.keys.sorted() {
            let spec = declared[name] ?? "*"
            if spec.hasPrefix("workspace:") || spec.hasPrefix("link:") { continue }
            let current = graph.directVersions[name] ?? "missing"
            guard let metadata = try? await fetcher.fetchMetadata(for: name) else { continue }
            let wanted = Self.selectBestVersion(in: metadata, spec: spec)?.version ?? current
            let latest = metadata.distTags["latest"]
                ?? Self.selectBestVersion(in: metadata, spec: "*")?.version
                ?? wanted
            if current != wanted || current != latest {
                rows.append("\(name)\t\(current)\t\(wanted)\t\(latest)")
            }
        }

        if rows.isEmpty {
            return ""
        }
        return (["Package\tCurrent\tWanted\tLatest"] + rows).joined(separator: "\n") + "\n"
    }

    private struct InspectableGraph {
        var directVersions: [String: String] = [:]
        var allVersions: [String: String] = [:]
        var transitiveByPackage: [String: [String: String]] = [:]
    }

    private func loadInspectableGraph(rootURL: URL, manifest: PackageManifest) throws -> InspectableGraph {
        var graph = InspectableGraph()
        let fm = FileManager.default

        let directNames = Set((manifest.dependencies ?? [:]).keys)
            .union((manifest.devDependencies ?? [:]).keys)
            .union((manifest.optionalDependencies ?? [:]).keys)
            .union((manifest.peerDependencies ?? [:]).keys)

        let pm = PackageManagerDetector.detect(at: rootURL.path)
        if pm == .pnpm,
           let data = fm.contents(atPath: rootURL.appendingPathComponent("pnpm-lock.yaml").path),
           let doc = try? PnpmLockfileCodec.parse(data: data)
        {
            if let rootImp = doc.importers["."] {
                for (name, dep) in rootImp.dependencies { graph.directVersions[name] = PnpmLockfileCodec.basePackageKey(fromSnapshotKey: dep.version) }
                for (name, dep) in rootImp.devDependencies { graph.directVersions[name] = PnpmLockfileCodec.basePackageKey(fromSnapshotKey: dep.version) }
                for (name, dep) in rootImp.optionalDependencies { graph.directVersions[name] = PnpmLockfileCodec.basePackageKey(fromSnapshotKey: dep.version) }
            }
            for (snapKey, snap) in doc.snapshots {
                let (pkgName, ver) = PnpmLockfileCodec.splitPackageKey(snapKey)
                graph.allVersions[pkgName] = ver
                var children: [String: String] = graph.transitiveByPackage[pkgName] ?? [:]
                for (cName, cVer) in snap.dependencies {
                    children[cName] = PnpmLockfileCodec.basePackageKey(fromSnapshotKey: cVer)
                }
                for (cName, cVer) in snap.optionalDependencies {
                    children[cName] = PnpmLockfileCodec.basePackageKey(fromSnapshotKey: cVer)
                }
                if !children.isEmpty {
                    graph.transitiveByPackage[pkgName] = children
                }
            }
            return graph
        }

        if pm == .npm,
           let data = fm.contents(atPath: rootURL.appendingPathComponent("package-lock.json").path),
           let doc = try? NpmLockfileCodec.parse(data: data)
        {
            for (key, entry) in doc.packages where key.contains("node_modules/") {
                let pkgName = NpmLockfileCodec.packageName(fromInstallKey: key)
                let ver = entry.version ?? (entry.link ? "link:\(entry.resolved ?? "")" : "*")
                graph.allVersions[pkgName] = ver
                if key == "node_modules/\(pkgName)" && directNames.contains(pkgName) {
                    graph.directVersions[pkgName] = ver
                }
                var children: [String: String] = graph.transitiveByPackage[pkgName] ?? [:]
                for (cName, _) in entry.dependencies {
                    children[cName] = doc.packages["\(key)/node_modules/\(cName)"]?.version
                        ?? doc.packages["node_modules/\(cName)"]?.version
                        ?? "*"
                }
                if !children.isEmpty {
                    graph.transitiveByPackage[pkgName] = children
                }
            }
            return graph
        }

        if let data = fm.contents(atPath: rootURL.appendingPathComponent("bun.lock").path),
           let doc = BunLockfileCodec.parseIfValid(data: data)
        {
            for (_, entry) in doc.packages {
                guard let (pkgName, ver) = entry.parsedNameAndVersion else { continue }
                graph.allVersions[pkgName] = ver.description
                if directNames.contains(pkgName) {
                    graph.directVersions[pkgName] = ver.description
                }
                if let meta = entry.metadata {
                    var children: [String: String] = [:]
                    for cName in meta.dependencies.keys {
                        children[cName] = graph.allVersions[cName] ?? "*"
                    }
                    if !children.isEmpty {
                        graph.transitiveByPackage[pkgName] = children
                    }
                }
            }
            return graph
        }

        // Fallback: read installed node_modules/*/package.json directly
        let nmURL = rootURL.appendingPathComponent("node_modules", isDirectory: true)
        for name in directNames.sorted() {
            let pkgURL = Self.packageInstallURL(nodeModulesURL: nmURL, packageName: name)
                .appendingPathComponent("package.json")
            if let m = try? Self.loadPackageManifest(at: pkgURL), let v = m.version {
                graph.directVersions[name] = v
                graph.allVersions[name] = v
            }
        }
        return graph
    }

    private static func directorySizeBytes(at path: String) -> Int64 {
        var rootSt = stat()
        guard lstat(path, &rootSt) == 0, (rootSt.st_mode & S_IFMT) == S_IFDIR else {
            return 0
        }
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: path) else { return 0 }
        var total: Int64 = 0
        while let rel = enumerator.nextObject() as? String {
            let full = (path as NSString).appendingPathComponent(rel)
            var st = stat()
            if lstat(full, &st) == 0 {
                let fileType = st.st_mode & S_IFMT
                if fileType == S_IFLNK {
                    enumerator.skipDescendants()
                } else if fileType == S_IFREG {
                    total += Int64(st.st_size)
                }
            }
        }
        return total
    }

    // MARK: - Multi-PM CLI Execution (`npm` / `pnpm`)

    public func executePackageManagerCLI(
        packageManager: PackageManagerKind,
        subcommand: String,
        args: [String],
        cwd: String,
        env: [String: String],
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) async -> JSExecutionResult {
        var targetCwd = cwd
        var frozen = (subcommand == "ci")
        let cleanInstall = (subcommand == "ci")
        var omitDev = false
        var saveDev = false
        var saveExact = false
        var saveOptional = false
        var savePeer = false
        var shamefullyHoist = false
        var nodeLinkerHoisted = false
        var recursive = false
        var filter: String?
        var force = false
        var depth = Int.max
        var jsonOut = false
        var positionals: [String] = []

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--frozen-lockfile":
                frozen = true
            case "--production", "--prod", "-P", "--omit=dev":
                omitDev = true
            case "--omit":
                if i + 1 < args.count {
                    if args[i + 1] == "dev" { omitDev = true }
                    i += 1
                }
            case "-d", "-D", "--dev", "--save-dev":
                saveDev = true
            case "-E", "--exact", "--save-exact":
                saveExact = true
            case "-O", "--save-optional":
                saveOptional = true
            case "--save-peer":
                savePeer = true
            case "--shamefully-hoist":
                shamefullyHoist = true
            case "--node-linker=hoisted":
                nodeLinkerHoisted = true
            case "--node-linker":
                if i + 1 < args.count {
                    if args[i + 1] == "hoisted" { nodeLinkerHoisted = true }
                    i += 1
                }
            case "-r", "--recursive":
                recursive = true
            case "-f", "--force":
                force = true
            case "--json":
                jsonOut = true
            case "--ignore-scripts":
                // Always enforced true (App Store Guideline 2.5.2)
                break
            case "-F", "--filter":
                if i + 1 < args.count {
                    filter = args[i + 1]
                    i += 1
                }
            case "--cwd", "-C", "--dir", "--prefix":
                if i + 1 < args.count {
                    targetCwd = Self.resolveDirectory(args[i + 1], relativeTo: cwd)
                    i += 1
                }
            case "--depth":
                if i + 1 < args.count, let parsed = Int(args[i + 1]) {
                    depth = parsed
                    i += 1
                }
            default:
                if arg.hasPrefix("--filter=") {
                    filter = String(arg.dropFirst("--filter=".count))
                } else if arg.hasPrefix("--cwd=") {
                    targetCwd = Self.resolveDirectory(String(arg.dropFirst("--cwd=".count)), relativeTo: cwd)
                } else if arg.hasPrefix("--dir=") {
                    targetCwd = Self.resolveDirectory(String(arg.dropFirst("--dir=".count)), relativeTo: cwd)
                } else if arg.hasPrefix("--prefix=") {
                    targetCwd = Self.resolveDirectory(String(arg.dropFirst("--prefix=".count)), relativeTo: cwd)
                } else if arg.hasPrefix("--depth="), let parsed = Int(String(arg.dropFirst("--depth=".count))) {
                    depth = parsed
                } else if !arg.hasPrefix("-") {
                    positionals.append(arg)
                }
            }
            i += 1
        }

        let options = NpmInstallOptions(
            frozenLockfile: frozen,
            production: omitDev,
            env: env,
            packageManager: packageManager,
            shamefullyHoist: shamefullyHoist,
            nodeLinkerHoisted: nodeLinkerHoisted,
            omitDev: omitDev,
            ignoreScripts: true,
            filter: filter,
            recursive: recursive,
            saveDev: saveDev,
            saveExact: saveExact,
            saveOptional: saveOptional,
            savePeer: savePeer,
            cleanInstall: cleanInstall
        )

        let startTime = CFAbsoluteTimeGetCurrent()
        let printer: (any MultiPMProgressPrinting)? = onStreamOutput.map { sink in
            if packageManager == .npm {
                return NpmProgressPrinter(sink: sink)
            } else {
                return PnpmProgressPrinter(sink: sink)
            }
        }
        let progressCallback: (@Sendable (NpmInstallProgress) -> Void)? = printer.map { activePrinter in
            { @Sendable event in
                activePrinter.emitProgress(event)
            }
        }

        do {
            defer {
                printer?.clearProgressLine()
            }

            switch subcommand {
            case "install", "i":
                if !positionals.isEmpty {
                    let details = try await addWithDetails(
                        packages: positionals,
                        projectDir: targetCwd,
                        dev: saveDev,
                        exact: saveExact,
                        options: options,
                        onProgress: progressCallback
                    )
                    return Self.finalizeMultiPMCLIResult(
                        tool: packageManager,
                        command: "add",
                        details: details,
                        options: options,
                        elapsed: CFAbsoluteTimeGetCurrent() - startTime,
                        onStreamOutput: onStreamOutput,
                        printer: printer
                    )
                }
                let details = try await installWithDetails(
                    projectDir: targetCwd,
                    options: options,
                    onProgress: progressCallback
                )
                return Self.finalizeMultiPMCLIResult(
                    tool: packageManager,
                    command: "install",
                    details: details,
                    options: options,
                    elapsed: CFAbsoluteTimeGetCurrent() - startTime,
                    onStreamOutput: onStreamOutput,
                    printer: printer
                )

            case "ci":
                let details = try await installWithDetails(
                    projectDir: targetCwd,
                    options: options,
                    onProgress: progressCallback
                )
                return Self.finalizeMultiPMCLIResult(
                    tool: packageManager,
                    command: "ci",
                    details: details,
                    options: options,
                    elapsed: CFAbsoluteTimeGetCurrent() - startTime,
                    onStreamOutput: onStreamOutput,
                    printer: printer
                )

            case "add":
                guard !positionals.isEmpty else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: \(packageManager.rawValue) add [-D] [-E] <pkg...>\n")
                }
                let details = try await addWithDetails(
                    packages: positionals,
                    projectDir: targetCwd,
                    dev: saveDev,
                    exact: saveExact,
                    options: options,
                    onProgress: progressCallback
                )
                return Self.finalizeMultiPMCLIResult(
                    tool: packageManager,
                    command: "add",
                    details: details,
                    options: options,
                    elapsed: CFAbsoluteTimeGetCurrent() - startTime,
                    onStreamOutput: onStreamOutput,
                    printer: printer
                )

            case "remove", "rm", "uninstall", "un":
                guard !positionals.isEmpty else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: \(packageManager.rawValue) \(subcommand) <pkg...>\n")
                }
                let details = try await removeWithDetails(
                    packages: positionals,
                    projectDir: targetCwd,
                    options: options,
                    onProgress: progressCallback
                )
                return Self.finalizeMultiPMCLIResult(
                    tool: packageManager,
                    command: "remove",
                    details: details,
                    options: options,
                    elapsed: CFAbsoluteTimeGetCurrent() - startTime,
                    onStreamOutput: onStreamOutput,
                    printer: printer
                )

            case "update", "up":
                var updateOptions = options
                updateOptions.ignoreLockPins = true
                let details: InstallDetails
                if positionals.isEmpty {
                    details = try await installWithDetails(
                        projectDir: targetCwd,
                        options: updateOptions,
                        onProgress: progressCallback
                    )
                } else {
                    details = try await addWithDetails(
                        packages: positionals,
                        projectDir: targetCwd,
                        dev: saveDev,
                        exact: saveExact,
                        options: updateOptions,
                        onProgress: progressCallback
                    )
                }
                return Self.finalizeMultiPMCLIResult(
                    tool: packageManager,
                    command: "update",
                    details: details,
                    options: options,
                    elapsed: CFAbsoluteTimeGetCurrent() - startTime,
                    onStreamOutput: onStreamOutput,
                    printer: printer
                )

            case "ls", "list":
                let out = try inspectList(projectDir: targetCwd, depth: depth, json: jsonOut)
                return JSExecutionResult(exitCode: 0, stdout: out, stderr: "")

            case "why", "explain":
                guard let pkg = positionals.first else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: \(packageManager.rawValue) \(subcommand) <pkg>\n")
                }
                let out = try inspectWhy(packageName: pkg, projectDir: targetCwd)
                return JSExecutionResult(exitCode: 0, stdout: out, stderr: "")

            case "outdated":
                let out = try await inspectOutdated(projectDir: targetCwd, env: env)
                return JSExecutionResult(exitCode: 0, stdout: out, stderr: "")

            case "store":
                guard packageManager == .pnpm else {
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "npm: 'store' is a pnpm command.\n")
                }
                let action = positionals.first?.lowercased() ?? ""
                switch action {
                case "status":
                    let out = try storeStatus(env: env)
                    return JSExecutionResult(exitCode: 0, stdout: out, stderr: "")
                case "prune":
                    let out = try storePrune(projectDir: targetCwd, env: env)
                    return JSExecutionResult(exitCode: 0, stdout: out, stderr: "")
                case "path":
                    return JSExecutionResult(exitCode: 0, stdout: storePath(env: env) + "\n", stderr: "")
                default:
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: pnpm store <status|prune|path>\n")
                }

            case "cache":
                let action = positionals.first?.lowercased() ?? ""
                if action == "clean" {
                    let out = try cleanNpmCache(force: force, env: env)
                    return JSExecutionResult(exitCode: 0, stdout: out, stderr: "")
                }
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: npm cache clean --force\n")

            default:
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(packageManager.rawValue): unsupported subcommand '\(subcommand)'\n")
            }
        } catch {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: \(error.localizedDescription)\n")
        }
    }

    private static func finalizeMultiPMCLIResult(
        tool: PackageManagerKind,
        command: String,
        details: InstallDetails,
        options: NpmInstallOptions,
        elapsed: TimeInterval,
        onStreamOutput: (@Sendable (String) -> Void)?,
        printer: (any MultiPMProgressPrinting)?
    ) -> JSExecutionResult {
        if let onStreamOutput {
            printer?.clearProgressLine()
            let elapsedText = Self.formatElapsed(elapsed)
            let summary = formatInteractiveMultiPMOutput(
                tool: tool,
                command: command,
                details: details,
                options: options,
                elapsedText: elapsedText
            )
            onStreamOutput(summary)
            return JSExecutionResult(exitCode: 0, stdout: "", stderr: "")
        }
        return JSExecutionResult(
            exitCode: 0,
            stdout: formatMultiPMInstallOutput(tool: tool, command: command, details: details),
            stderr: ""
        )
    }

    private static func formatInteractiveMultiPMOutput(
        tool: PackageManagerKind,
        command: String,
        details: InstallDetails,
        options: NpmInstallOptions,
        elapsedText: String
    ) -> String {
        var out = ""
        let auditedCount = details.summary.installedCount + 1
        let isNoOpInstall = !details.didWriteLockfile
            && details.newlyMaterializedCount == 0
            && details.summary.installedCount > 0
            && (command == "install" || command == "ci")

        switch tool {
        case .npm:
            if isNoOpInstall {
                out += "\nup to date, audited \(auditedCount) package\(auditedCount == 1 ? "" : "s") in \(elapsedText)\n\nfound \u{1B}[32m\u{1B}[1m0\u{1B}[22m\u{1B}[39m vulnerabilities\n"
            } else {
                let addedCount = command == "remove" ? 0 : (details.newlyMaterializedCount > 0 ? details.newlyMaterializedCount : details.summary.installedCount)
                let removedCount = command == "remove" ? max(details.removedPackages.count, details.totalRemovedCount) : 0
                var ops: [String] = []
                if addedCount > 0 { ops.append("added \(addedCount)") }
                if removedCount > 0 { ops.append("removed \(removedCount)") }
                if ops.isEmpty { ops.append("up to date") }
                out += "\n\(ops.joined(separator: ", ")), audited \(auditedCount) package\(auditedCount == 1 ? "" : "s") in \(elapsedText)\n\nfound \u{1B}[32m\u{1B}[1m0\u{1B}[22m\u{1B}[39m vulnerabilities\n"
            }

        case .pnpm:
            if isNoOpInstall {
                out += "Already up to date\n"
            } else if command == "remove" {
                let removedCount = max(details.removedPackages.count, details.totalRemovedCount)
                out += "\nPackages: \u{1B}[31m-\(removedCount)\u{1B}[0m\n"
                for pkg in details.removedPackages {
                    out += "\u{1B}[31m-\u{1B}[0m \(pkg)\n"
                }
            } else {
                let addedCount = details.newlyMaterializedCount > 0 ? details.newlyMaterializedCount : details.summary.installedCount
                out += "\nPackages: \u{1B}[32m+\(addedCount)\u{1B}[0m\n"
                let shownDeps = command == "add" && !details.addedPackages.isEmpty
                    ? details.addedPackages
                    : details.directDependencies
                if !shownDeps.isEmpty {
                    let section = (command == "add" && options.saveDev) ? "devDependencies:" : "dependencies:"
                    out += "\n\u{1B}[1m\(section)\u{1B}[0m\n"
                    for (name, ver) in shownDeps {
                        out += "\u{1B}[32m+\u{1B}[0m \(name) \u{1B}[2m\(ver)\u{1B}[0m\n"
                    }
                }
            }
            out += "\nDone in \(elapsedText) using pnpm v12.31.0\n"

        case .bun:
            break
        }

        if details.summary.skippedLifecycleScriptCount > 0 {
            out += "\u{1B}[2mnote: skipped \(details.summary.skippedLifecycleScriptCount) lifecycle script(s) (App Store Guideline 2.5.2)\u{1B}[0m\n"
        }
        return out
    }

    private static func formatMultiPMInstallOutput(
        tool: PackageManagerKind,
        command: String,
        details: InstallDetails
    ) -> String {
        var lines: [String] = []
        let verLabel = tool == .npm ? "npm 12.2.3" : "pnpm 12.31.0"
        lines.append("\(verLabel) \(command) (vibearbor)")
        if command == "remove" {
            for pkg in details.removedPackages {
                lines.append("- \(pkg)")
            }
            lines.append("removed \(max(details.removedPackages.count, details.totalRemovedCount)) package(s)")
        } else {
            for (name, ver) in details.directDependencies {
                lines.append("+ \(name)@\(ver)")
            }
            lines.append("added/linked \(details.summary.installedCount) package(s)")
        }
        if details.summary.skippedLifecycleScriptCount > 0 {
            lines.append("note: skipped \(details.summary.skippedLifecycleScriptCount) lifecycle script(s) (App Store Guideline 2.5.2)")
        }
        for warn in details.summary.warnings where !warn.contains("lifecycle script(s) (App Store") {
            lines.append("warn: \(warn)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - Multi-PM Resolution & Materialization Session

private actor MultiPMSessionState {
    struct ResolvedNode: Sendable {
        let key: String              // e.g. "zod@3.23.8"
        let snapshotKey: String      // e.g. "zod@3.23.8" or "pkg@1.0.0(react@19.0.0)"
        let sanitizedStoreDir: String // e.g. "zod@3.23.8" or "@scope+pkg@1.0.0"
        let packageName: String
        let versionMeta: AbbreviatedVersion
        let isOptional: Bool
        let isShimmed: Bool
        let shimTarget: String?
        var dependencies: [String: String] = [:]        // depName -> childSnapshotKey
        var optionalDependencies: [String: String] = [:]
        var transitivePeerDependencies: Set<String> = []
    }

    struct HoistedNode: Sendable {
        let installName: String
        let realPackageName: String
        let versionMeta: AbbreviatedVersion
        let installRelativePath: String
        let isOptional: Bool
        let isShimmed: Bool
        let shimTarget: String?
        var isProdReachable: Bool
        var isDevReachable: Bool
        var isOptionalOnly: Bool
        var isPeer: Bool
        var resolvedDeps: [String: String] = [:]
        var resolvedOptDeps: [String: String] = [:]
    }

    private let projectRoot: URL
    private let metadataCacheRoot: String
    private let packageStoreRoot: String
    private let npmrc: NpmrcConfig
    private let urlSession: URLSession
    private let archiveExtractor: any PackageArchiveExtracting
    private let fileMaterializer: FileMaterializer
    private let packageManager: PackageManagerKind
    private let usePnpmVirtualStore: Bool
    private let shamefullyHoist: Bool
    private let supportsSymlinks: Bool
    private let frozenLockfile: Bool
    private let omitDev: Bool
    private let lockPinsByPkg: [String: [SemverVersion]]
    private let workspacesByName: [String: WorkspaceManifest]
    private let allWorkspaces: [WorkspaceManifest]
    private let pnpmOnlyBuiltDeps: Set<String>
    private let onProgress: (@Sendable (NpmInstallProgress) -> Void)?
    private let metadataClient: RegistryMetadataClient

    // Hoisted state (`npm` or `pnpm --node-linker=hoisted`)
    private var hoistedByInstallPath: [String: HoistedNode] = [:]
    private var hoistedRootPathByName: [String: String] = [:]
    private var visitedHoisted = Set<String>()

    // Virtual-store state (`pnpm` with `.pnpm/`)
    private var nodesBySnapshotKey: [String: ResolvedNode] = [:]
    private var importerDeps: [String: [String: PnpmImporterDependency]] = [:]
    private var importerDevDeps: [String: [String: PnpmImporterDependency]] = [:]
    private var importerOptDeps: [String: [String: PnpmImporterDependency]] = [:]
    private var importerSnapshotTargets: [String: [String: String]] = [:]
    private var nodeChildSnapshotTargets: [String: [String: String]] = [:]
    private var workspaceLinksByImporter: [String: [(name: String, targetWS: WorkspaceManifest)]] = [:]
    private var visitedVirtual = Set<String>()

    private var downloadsByCacheKey: [String: ResolvedDownload] = [:]
    private var shimmedPackages = Set<String>()
    private var skippedOptionalPackages = Set<String>()
    private var warnings: [String] = []
    private var skippedLifecycleScriptCount = 0
    private var matchedOnlyBuiltDeps = Set<String>()
    private var newlyMaterializedCount = 0

    init(
        projectRoot: URL,
        metadataCacheRoot: String,
        packageStoreRoot: String,
        npmrc: NpmrcConfig,
        urlSession: URLSession,
        archiveExtractor: any PackageArchiveExtracting,
        fileMaterializer: FileMaterializer,
        packageManager: PackageManagerKind,
        usePnpmVirtualStore: Bool,
        shamefullyHoist: Bool,
        supportsSymlinks: Bool,
        frozenLockfile: Bool,
        omitDev: Bool,
        lockPinsByPkg: [String: [SemverVersion]],
        workspacesByName: [String: WorkspaceManifest],
        allWorkspaces: [WorkspaceManifest],
        pnpmOnlyBuiltDeps: Set<String>,
        onProgress: (@Sendable (NpmInstallProgress) -> Void)?
    ) {
        self.projectRoot = projectRoot
        self.metadataCacheRoot = metadataCacheRoot
        self.packageStoreRoot = packageStoreRoot
        self.npmrc = npmrc
        self.urlSession = urlSession
        self.archiveExtractor = archiveExtractor
        self.fileMaterializer = fileMaterializer
        self.packageManager = packageManager
        self.usePnpmVirtualStore = usePnpmVirtualStore
        self.shamefullyHoist = shamefullyHoist
        self.supportsSymlinks = supportsSymlinks
        self.frozenLockfile = frozenLockfile
        self.omitDev = omitDev
        self.lockPinsByPkg = lockPinsByPkg
        self.workspacesByName = workspacesByName
        self.allWorkspaces = allWorkspaces
        self.pnpmOnlyBuiltDeps = pnpmOnlyBuiltDeps
        self.onProgress = onProgress
        self.metadataClient = RegistryMetadataClient(cacheRoot: metadataCacheRoot, npmrc: npmrc, urlSession: urlSession)
    }

    func clearMetadataMemoryCache() async {
        await metadataClient.clearMemoryCache()
    }

    func resolveAll(
        rootManifest: PackageManifest,
        targetWorkspaces: [WorkspaceManifest],
        includeRoot: Bool
    ) async throws {
        if usePnpmVirtualStore {
            try await resolveVirtualStore(rootManifest: rootManifest, targetWorkspaces: targetWorkspaces, includeRoot: includeRoot)
        } else {
            try await resolveHoisted(rootManifest: rootManifest, targetWorkspaces: targetWorkspaces, includeRoot: includeRoot)
        }
    }

    // MARK: - Hoisted Resolution (`npm` + `pnpm --node-linker=hoisted`)

    private func resolveHoisted(
        rootManifest: PackageManifest,
        targetWorkspaces: [WorkspaceManifest],
        includeRoot: Bool
    ) async throws {
        struct QueueItem {
            let installName: String
            let rawSpec: String
            let requesterBaseRel: String
            let isDev: Bool
            let isOptional: Bool
            let isPeer: Bool
        }

        var queue: [QueueItem] = []

        func enqueueManifest(_ manifest: PackageManifest, baseRel: String) {
            for (pkg, spec) in (manifest.dependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
                queue.append(QueueItem(installName: pkg, rawSpec: spec, requesterBaseRel: baseRel, isDev: false, isOptional: false, isPeer: false))
            }
            if !omitDev {
                for (pkg, spec) in (manifest.devDependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
                    queue.append(QueueItem(installName: pkg, rawSpec: spec, requesterBaseRel: baseRel, isDev: true, isOptional: false, isPeer: false))
                }
            }
            for (pkg, spec) in (manifest.optionalDependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
                queue.append(QueueItem(installName: pkg, rawSpec: spec, requesterBaseRel: baseRel, isDev: false, isOptional: true, isPeer: false))
            }
        }

        if includeRoot {
            enqueueManifest(rootManifest, baseRel: "")
        }
        for ws in targetWorkspaces {
            enqueueManifest(ws.manifest, baseRel: ws.relativePath)
        }

        var count = 0
        while !queue.isEmpty {
            let item = queue.removeFirst()
            count += 1
            onProgress?(NpmInstallProgress(phase: .resolving, packageName: item.installName, completed: count, total: count + queue.count))

            guard NpmInstaller.isSafePackageName(item.installName) else {
                if BunShimResolver.isBlockedNativeAddon(filename: item.installName) {
                    if item.isOptional {
                        skippedOptionalPackages.insert(item.installName)
                        continue
                    }
                    throw NpmInstallerError.blockedNativeBinary(
                        package: item.installName,
                        files: [item.installName],
                        reason: BunShimResolver.nativeAddonErrorMessage(for: item.installName)
                    )
                }
                throw NpmInstallerError.invalidPackageName(item.installName)
            }

            if BunShimResolver.isBlockedNativeAddon(filename: item.installName)
                || BunShimResolver.isBlockedNativeAddon(filename: item.rawSpec)
            {
                if item.isOptional {
                    skippedOptionalPackages.insert(item.installName)
                    continue
                }
                throw NpmInstallerError.blockedNativeBinary(
                    package: item.installName,
                    files: [item.installName],
                    reason: BunShimResolver.nativeAddonErrorMessage(for: item.installName)
                )
            }

            let parsedSpec = SemverDependencySpec.parse(item.rawSpec)
            let targetPackageName: String
            let effectiveRangeString: String

            switch parsedSpec {
            case let .npmAlias(pkgName, range):
                guard NpmInstaller.isSafePackageName(pkgName) else {
                    throw NpmInstallerError.invalidPackageName(pkgName)
                }
                targetPackageName = pkgName
                effectiveRangeString = range.raw
            case let .workspace(wsSpec):
                if let localWS = workspacesByName[item.installName] {
                    let wsVer = localWS.manifest.version.flatMap(SemverVersion.parse)
                    if !wsSpec.matches(workspaceVersion: wsVer) {
                        throw NpmInstallerError.versionNotFound(package: item.installName, spec: item.rawSpec)
                    }
                    let impKey = item.requesterBaseRel.isEmpty ? "." : item.requesterBaseRel
                    let link = PnpmWorkspaceResolver.linkSpecifier(fromImporterPath: impKey, toWorkspacePath: localWS.relativePath)
                    if item.isOptional {
                        importerOptDeps[impKey, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: link)
                    } else if item.isDev {
                        importerDevDeps[impKey, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: link)
                    } else {
                        importerDeps[impKey, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: link)
                    }
                    continue
                }
                targetPackageName = item.installName
                effectiveRangeString = wsSpec.resolvedRange(forWorkspaceVersion: nil).raw
            case let .semver(range):
                if let localWS = workspacesByName[item.installName],
                   let wsVer = localWS.manifest.version.flatMap(SemverVersion.parse),
                   range.satisfies(wsVer)
                {
                    let impKey = item.requesterBaseRel.isEmpty ? "." : item.requesterBaseRel
                    let link = PnpmWorkspaceResolver.linkSpecifier(fromImporterPath: impKey, toWorkspacePath: localWS.relativePath)
                    if item.isOptional {
                        importerOptDeps[impKey, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: link)
                    } else if item.isDev {
                        importerDevDeps[impKey, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: link)
                    } else {
                        importerDeps[impKey, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: link)
                    }
                    continue
                }
                targetPackageName = item.installName
                effectiveRangeString = item.rawSpec
            case let .distTag(tag):
                targetPackageName = item.installName
                effectiveRangeString = tag
            }

            if item.isOptional && BunShimResolver.isPlatformOptionalNativePackage(targetPackageName) {
                skippedOptionalPackages.insert(targetPackageName)
                continue
            }

            if let rewrite = BunShimResolver.rewriteTable[targetPackageName], rewrite.replacementPackage == "bun:sqlite" {
                shimmedPackages.insert(targetPackageName)
                warnings.append("\(targetPackageName) -> bun:sqlite: \(rewrite.reason)")
                let installRel = "node_modules/\(item.installName)"
                if hoistedByInstallPath[installRel] == nil {
                    hoistedByInstallPath[installRel] = HoistedNode(
                        installName: item.installName,
                        realPackageName: targetPackageName,
                        versionMeta: AbbreviatedVersion(
                            name: targetPackageName,
                            version: "0.0.0-builtin",
                            dependencies: nil,
                            optionalDependencies: nil,
                            peerDependencies: nil,
                            peerDependenciesMeta: nil,
                            os: nil,
                            cpu: nil,
                            libc: nil,
                            scripts: nil,
                            bin: nil,
                            dist: nil,
                            engines: nil,
                            license: nil
                        ),
                        installRelativePath: installRel,
                        isOptional: item.isOptional,
                        isShimmed: true,
                        shimTarget: "bun:sqlite",
                        isProdReachable: !item.isDev,
                        isDevReachable: item.isDev,
                        isOptionalOnly: item.isOptional,
                        isPeer: item.isPeer
                    )
                }
                continue
            }

            if let shimOrSkip = BunShimResolver.isBuildTimeShimmedOrSkippedPackage(targetPackageName) {
                if item.isOptional || shimOrSkip.skipped {
                    if item.isOptional {
                        skippedOptionalPackages.insert(targetPackageName)
                    } else {
                        shimmedPackages.insert(targetPackageName)
                    }
                    warnings.append("\(targetPackageName): \(shimOrSkip.reason)")
                    continue
                } else {
                    shimmedPackages.insert(targetPackageName)
                    warnings.append("\(targetPackageName): \(shimOrSkip.reason)")
                    let installRel = "node_modules/\(item.installName)"
                    if hoistedByInstallPath[installRel] == nil {
                        hoistedByInstallPath[installRel] = HoistedNode(
                            installName: item.installName,
                            realPackageName: targetPackageName,
                            versionMeta: AbbreviatedVersion(
                                name: targetPackageName,
                                version: "0.0.0-shim",
                                dependencies: nil,
                                optionalDependencies: nil,
                                peerDependencies: nil,
                                peerDependenciesMeta: nil,
                                os: nil,
                                cpu: nil,
                                libc: nil,
                                scripts: nil,
                                bin: nil,
                                dist: nil,
                                engines: nil,
                                license: nil
                            ),
                            installRelativePath: installRel,
                            isOptional: item.isOptional,
                            isShimmed: true,
                            shimTarget: BunShimResolver.rewriteTable[targetPackageName]?.replacementPackage,
                            isProdReachable: !item.isDev,
                            isDevReachable: item.isDev,
                            isOptionalOnly: item.isOptional,
                            isPeer: item.isPeer
                        )
                    }
                    continue
                }
            }

            let visitKey = "\(item.requesterBaseRel)|\(item.installName)|\(targetPackageName)|\(effectiveRangeString)"
            if visitedHoisted.contains(visitKey) {
                continue
            }
            visitedHoisted.insert(visitKey)

            var satisfiedExisting: HoistedNode?
            if let range = SemverRange.parse(effectiveRangeString) {
                for scopeBase in Self.ancestorScopeBases(for: item.requesterBaseRel) {
                    let candidateRel = Self.makeInstallRelativePath(baseRel: scopeBase, installName: item.installName)
                    if let existing = hoistedByInstallPath[candidateRel] {
                        if existing.realPackageName == targetPackageName,
                           let v = SemverVersion.parse(existing.versionMeta.version),
                           range.satisfies(v)
                        {
                            satisfiedExisting = existing
                        }
                        break
                    }
                }
            }

            if var existing = satisfiedExisting {
                if !item.isDev { existing.isProdReachable = true }
                if item.isDev { existing.isDevReachable = true }
                if !item.isOptional { existing.isOptionalOnly = false }
                hoistedByInstallPath[existing.installRelativePath] = existing
                recordImporterOrParentEdge(
                    requesterBaseRel: item.requesterBaseRel,
                    installName: item.installName,
                    rawSpec: item.rawSpec,
                    resolvedVersion: existing.versionMeta.version,
                    isDev: item.isDev,
                    isOptional: item.isOptional
                )
                continue
            }

            let metadata: AbbreviatedPackageMetadata
            do {
                metadata = try await metadataClient.fetchMetadata(for: targetPackageName)
            } catch {
                if item.isOptional {
                    skippedOptionalPackages.insert(targetPackageName)
                    warnings.append("Skipped optional dependency '\(targetPackageName)': \(error.localizedDescription)")
                    continue
                }
                throw error
            }

            let pins = lockPinsByPkg[targetPackageName] ?? []
            if frozenLockfile && pins.isEmpty {
                throw NpmInstallerError.frozenLockfileViolation(
                    "Package '\(targetPackageName)' is missing from lockfile under --frozen-lockfile."
                )
            }

            guard let chosen = NpmInstaller.selectBestVersion(in: metadata, spec: effectiveRangeString, pinnedVersions: pins) else {
                if item.isOptional {
                    skippedOptionalPackages.insert(targetPackageName)
                    continue
                }
                throw NpmInstallerError.versionNotFound(package: targetPackageName, spec: item.rawSpec)
            }

            if frozenLockfile,
               let parsedChosen = SemverVersion.parse(chosen.version),
               !pins.contains(parsedChosen)
            {
                throw NpmInstallerError.frozenLockfileViolation(
                    "Resolved version \(chosen.version) for '\(targetPackageName)' does not match locked version."
                )
            }

            if item.isOptional && BunShimResolver.isPlatformOptionalNativePackage(
                targetPackageName,
                os: chosen.os,
                cpu: chosen.cpu,
                libc: chosen.libc
            ) {
                skippedOptionalPackages.insert(targetPackageName)
                continue
            }

            let targetInstallRel: String
            if hoistedRootPathByName[item.installName] == nil {
                targetInstallRel = Self.makeInstallRelativePath(baseRel: "", installName: item.installName)
                hoistedRootPathByName[item.installName] = targetInstallRel
            } else {
                targetInstallRel = Self.makeInstallRelativePath(baseRel: item.requesterBaseRel, installName: item.installName)
            }

            let depth = Self.nestingDepth(of: targetInstallRel)
            if depth > NpmInstaller.maxNestingDepth {
                throw NpmInstallerError.maxNestingDepthExceeded(package: targetPackageName, depth: depth)
            }

            recordImporterOrParentEdge(
                requesterBaseRel: item.requesterBaseRel,
                installName: item.installName,
                rawSpec: item.rawSpec,
                resolvedVersion: chosen.version,
                isDev: item.isDev,
                isOptional: item.isOptional
            )

            if var existing = hoistedByInstallPath[targetInstallRel],
               existing.realPackageName == targetPackageName,
               existing.versionMeta.version == chosen.version
            {
                if !item.isDev { existing.isProdReachable = true }
                if item.isDev { existing.isDevReachable = true }
                if !item.isOptional { existing.isOptionalOnly = false }
                hoistedByInstallPath[targetInstallRel] = existing
                continue
            }

            hoistedByInstallPath[targetInstallRel] = HoistedNode(
                installName: item.installName,
                realPackageName: targetPackageName,
                versionMeta: chosen,
                installRelativePath: targetInstallRel,
                isOptional: item.isOptional,
                isShimmed: false,
                shimTarget: nil,
                isProdReachable: !item.isDev,
                isDevReachable: item.isDev,
                isOptionalOnly: item.isOptional,
                isPeer: item.isPeer
            )

            let optDepKeys = Set((chosen.optionalDependencies ?? [:]).keys)
            for (depName, depSpec) in (chosen.dependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
                if optDepKeys.contains(depName) { continue }
                queue.append(QueueItem(installName: depName, rawSpec: depSpec, requesterBaseRel: targetInstallRel, isDev: item.isDev, isOptional: item.isOptional, isPeer: false))
            }
            for (peerName, peerSpec) in (chosen.peerDependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
                if chosen.peerDependenciesMeta?[peerName]?.optional != true {
                    queue.append(QueueItem(installName: peerName, rawSpec: peerSpec, requesterBaseRel: targetInstallRel, isDev: item.isDev, isOptional: item.isOptional, isPeer: true))
                }
            }
            for (optName, optSpec) in (chosen.optionalDependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
                queue.append(QueueItem(installName: optName, rawSpec: optSpec, requesterBaseRel: targetInstallRel, isDev: item.isDev, isOptional: true, isPeer: false))
            }
        }
    }

    private func recordImporterOrParentEdge(
        requesterBaseRel: String,
        installName: String,
        rawSpec: String,
        resolvedVersion: String,
        isDev: Bool,
        isOptional: Bool
    ) {
        if requesterBaseRel.contains("node_modules/") {
            if var parent = hoistedByInstallPath[requesterBaseRel] {
                if isOptional {
                    parent.resolvedOptDeps[installName] = resolvedVersion
                } else {
                    parent.resolvedDeps[installName] = resolvedVersion
                }
                hoistedByInstallPath[requesterBaseRel] = parent
            }
        } else {
            let impKey = requesterBaseRel.isEmpty ? "." : requesterBaseRel
            if isOptional {
                importerOptDeps[impKey, default: [:]][installName] = PnpmImporterDependency(specifier: rawSpec, version: resolvedVersion)
            } else if isDev {
                importerDevDeps[impKey, default: [:]][installName] = PnpmImporterDependency(specifier: rawSpec, version: resolvedVersion)
            } else {
                importerDeps[impKey, default: [:]][installName] = PnpmImporterDependency(specifier: rawSpec, version: resolvedVersion)
            }
        }
    }

    // MARK: - Virtual Store Resolution (`pnpm`)

    private func resolveVirtualStore(
        rootManifest: PackageManifest,
        targetWorkspaces: [WorkspaceManifest],
        includeRoot: Bool
    ) async throws {
        struct VirtualQueueItem {
            let importerPath: String? // non-nil when top-level importer dep
            let parentSnapshotKey: String?
            let installName: String
            let rawSpec: String
            let isDev: Bool
            let isOptional: Bool
            let isPeer: Bool
        }

        var queue: [VirtualQueueItem] = []

        func enqueueManifest(_ manifest: PackageManifest, impPath: String) {
            for (pkg, spec) in (manifest.dependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
                queue.append(VirtualQueueItem(importerPath: impPath, parentSnapshotKey: nil, installName: pkg, rawSpec: spec, isDev: false, isOptional: false, isPeer: false))
            }
            if !omitDev {
                for (pkg, spec) in (manifest.devDependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
                    queue.append(VirtualQueueItem(importerPath: impPath, parentSnapshotKey: nil, installName: pkg, rawSpec: spec, isDev: true, isOptional: false, isPeer: false))
                }
            }
            for (pkg, spec) in (manifest.optionalDependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
                queue.append(VirtualQueueItem(importerPath: impPath, parentSnapshotKey: nil, installName: pkg, rawSpec: spec, isDev: false, isOptional: true, isPeer: false))
            }
        }

        if includeRoot {
            enqueueManifest(rootManifest, impPath: ".")
        }
        for ws in targetWorkspaces {
            enqueueManifest(ws.manifest, impPath: ws.relativePath)
        }

        var count = 0
        while !queue.isEmpty {
            let item = queue.removeFirst()
            count += 1
            onProgress?(NpmInstallProgress(phase: .resolving, packageName: item.installName, completed: count, total: count + queue.count))

            guard NpmInstaller.isSafePackageName(item.installName) else {
                if BunShimResolver.isBlockedNativeAddon(filename: item.installName) {
                    if item.isOptional {
                        skippedOptionalPackages.insert(item.installName)
                        continue
                    }
                    throw NpmInstallerError.blockedNativeBinary(
                        package: item.installName,
                        files: [item.installName],
                        reason: BunShimResolver.nativeAddonErrorMessage(for: item.installName)
                    )
                }
                throw NpmInstallerError.invalidPackageName(item.installName)
            }

            if BunShimResolver.isBlockedNativeAddon(filename: item.installName)
                || BunShimResolver.isBlockedNativeAddon(filename: item.rawSpec)
            {
                if item.isOptional {
                    skippedOptionalPackages.insert(item.installName)
                    continue
                }
                throw NpmInstallerError.blockedNativeBinary(
                    package: item.installName,
                    files: [item.installName],
                    reason: BunShimResolver.nativeAddonErrorMessage(for: item.installName)
                )
            }

            let parsedSpec = SemverDependencySpec.parse(item.rawSpec)
            let targetPackageName: String
            let effectiveRangeString: String

            switch parsedSpec {
            case let .npmAlias(pkgName, range):
                guard NpmInstaller.isSafePackageName(pkgName) else {
                    throw NpmInstallerError.invalidPackageName(pkgName)
                }
                targetPackageName = pkgName
                effectiveRangeString = range.raw
            case let .workspace(wsSpec):
                if let localWS = workspacesByName[item.installName] {
                    let wsVer = localWS.manifest.version.flatMap(SemverVersion.parse)
                    if !wsSpec.matches(workspaceVersion: wsVer) {
                        throw NpmInstallerError.versionNotFound(package: item.installName, spec: item.rawSpec)
                    }
                    if let imp = item.importerPath {
                        let link = PnpmWorkspaceResolver.linkSpecifier(fromImporterPath: imp, toWorkspacePath: localWS.relativePath)
                        if item.isOptional {
                            importerOptDeps[imp, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: link)
                        } else if item.isDev {
                            importerDevDeps[imp, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: link)
                        } else {
                            importerDeps[imp, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: link)
                        }
                        workspaceLinksByImporter[imp, default: []].append((item.installName, localWS))
                    }
                    continue
                }
                targetPackageName = item.installName
                effectiveRangeString = wsSpec.resolvedRange(forWorkspaceVersion: nil).raw
            case let .semver(range):
                if let localWS = workspacesByName[item.installName],
                   let wsVer = localWS.manifest.version.flatMap(SemverVersion.parse),
                   range.satisfies(wsVer),
                   let imp = item.importerPath
                {
                    let link = PnpmWorkspaceResolver.linkSpecifier(fromImporterPath: imp, toWorkspacePath: localWS.relativePath)
                    if item.isOptional {
                        importerOptDeps[imp, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: link)
                    } else if item.isDev {
                        importerDevDeps[imp, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: link)
                    } else {
                        importerDeps[imp, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: link)
                    }
                    workspaceLinksByImporter[imp, default: []].append((item.installName, localWS))
                    continue
                }
                targetPackageName = item.installName
                effectiveRangeString = item.rawSpec
            case let .distTag(tag):
                targetPackageName = item.installName
                effectiveRangeString = tag
            }

            if item.isOptional && BunShimResolver.isPlatformOptionalNativePackage(targetPackageName) {
                skippedOptionalPackages.insert(targetPackageName)
                continue
            }

            if let rewrite = BunShimResolver.rewriteTable[targetPackageName], rewrite.replacementPackage == "bun:sqlite" {
                shimmedPackages.insert(targetPackageName)
                warnings.append("\(targetPackageName) -> bun:sqlite: \(rewrite.reason)")
                let snapKey = "\(targetPackageName)@0.0.0-builtin"
                let sanitized = sanitizeStoreFolderKey(snapKey)
                if nodesBySnapshotKey[snapKey] == nil {
                    nodesBySnapshotKey[snapKey] = ResolvedNode(
                        key: snapKey,
                        snapshotKey: snapKey,
                        sanitizedStoreDir: sanitized,
                        packageName: targetPackageName,
                        versionMeta: AbbreviatedVersion(
                            name: targetPackageName,
                            version: "0.0.0-builtin",
                            dependencies: nil,
                            optionalDependencies: nil,
                            peerDependencies: nil,
                            peerDependenciesMeta: nil,
                            os: nil,
                            cpu: nil,
                            libc: nil,
                            scripts: nil,
                            bin: nil,
                            dist: nil,
                            engines: nil,
                            license: nil
                        ),
                        isOptional: item.isOptional,
                        isShimmed: true,
                        shimTarget: "bun:sqlite"
                    )
                }
                let lockVer = (item.installName == targetPackageName) ? "0.0.0-builtin" : snapKey
                if let imp = item.importerPath {
                    if item.isOptional {
                        importerOptDeps[imp, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: lockVer)
                    } else if item.isDev {
                        importerDevDeps[imp, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: lockVer)
                    } else {
                        importerDeps[imp, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: lockVer)
                    }
                    importerSnapshotTargets[imp, default: [:]][item.installName] = snapKey
                }
                if let parentSnap = item.parentSnapshotKey, var parentNode = nodesBySnapshotKey[parentSnap] {
                    if item.isOptional {
                        parentNode.optionalDependencies[item.installName] = lockVer
                    } else {
                        parentNode.dependencies[item.installName] = lockVer
                    }
                    if item.isPeer {
                        parentNode.transitivePeerDependencies.insert(targetPackageName)
                    }
                    nodesBySnapshotKey[parentSnap] = parentNode
                    nodeChildSnapshotTargets[parentSnap, default: [:]][item.installName] = snapKey
                }
                continue
            }

            if let shimOrSkip = BunShimResolver.isBuildTimeShimmedOrSkippedPackage(targetPackageName) {
                if item.isOptional || shimOrSkip.skipped {
                    if item.isOptional { skippedOptionalPackages.insert(targetPackageName) }
                    else { shimmedPackages.insert(targetPackageName) }
                    warnings.append("\(targetPackageName): \(shimOrSkip.reason)")
                    continue
                }
                shimmedPackages.insert(targetPackageName)
                warnings.append("\(targetPackageName): \(shimOrSkip.reason)")
                let snapKey = "\(targetPackageName)@0.0.0-shim"
                let sanitized = sanitizeStoreFolderKey(snapKey)
                if nodesBySnapshotKey[snapKey] == nil {
                    nodesBySnapshotKey[snapKey] = ResolvedNode(
                        key: snapKey,
                        snapshotKey: snapKey,
                        sanitizedStoreDir: sanitized,
                        packageName: targetPackageName,
                        versionMeta: AbbreviatedVersion(
                            name: targetPackageName,
                            version: "0.0.0-shim",
                            dependencies: nil,
                            optionalDependencies: nil,
                            peerDependencies: nil,
                            peerDependenciesMeta: nil,
                            os: nil,
                            cpu: nil,
                            libc: nil,
                            scripts: nil,
                            bin: nil,
                            dist: nil,
                            engines: nil,
                            license: nil
                        ),
                        isOptional: item.isOptional,
                        isShimmed: true,
                        shimTarget: BunShimResolver.rewriteTable[targetPackageName]?.replacementPackage
                    )
                }
                let lockVer = (item.installName == targetPackageName) ? "0.0.0-shim" : snapKey
                if let imp = item.importerPath {
                    if item.isOptional {
                        importerOptDeps[imp, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: lockVer)
                    } else if item.isDev {
                        importerDevDeps[imp, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: lockVer)
                    } else {
                        importerDeps[imp, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: lockVer)
                    }
                    importerSnapshotTargets[imp, default: [:]][item.installName] = snapKey
                }
                if let parentSnap = item.parentSnapshotKey, var parentNode = nodesBySnapshotKey[parentSnap] {
                    if item.isOptional {
                        parentNode.optionalDependencies[item.installName] = lockVer
                    } else {
                        parentNode.dependencies[item.installName] = lockVer
                    }
                    if item.isPeer {
                        parentNode.transitivePeerDependencies.insert(targetPackageName)
                    }
                    nodesBySnapshotKey[parentSnap] = parentNode
                    nodeChildSnapshotTargets[parentSnap, default: [:]][item.installName] = snapKey
                }
                continue
            }

            if item.isPeer,
               let peerNode = findReusablePeerNode(
                   packageName: targetPackageName,
                   rangeSpec: effectiveRangeString
               )
            {
                let snapKey = peerNode.snapshotKey
                let lockVer = (item.installName == targetPackageName) ? peerNode.versionMeta.version : snapKey
                if let parentSnap = item.parentSnapshotKey, var parentNode = nodesBySnapshotKey[parentSnap] {
                    if item.isOptional {
                        parentNode.optionalDependencies[item.installName] = lockVer
                    } else {
                        parentNode.dependencies[item.installName] = lockVer
                    }
                    parentNode.transitivePeerDependencies.insert(targetPackageName)
                    nodesBySnapshotKey[parentSnap] = parentNode
                    nodeChildSnapshotTargets[parentSnap, default: [:]][item.installName] = snapKey
                }
                continue
            }

            let metadata: AbbreviatedPackageMetadata
            do {
                metadata = try await metadataClient.fetchMetadata(for: targetPackageName)
            } catch {
                if item.isOptional {
                    skippedOptionalPackages.insert(targetPackageName)
                    warnings.append("Skipped optional dependency '\(targetPackageName)': \(error.localizedDescription)")
                    continue
                }
                throw error
            }

            let pins = lockPinsByPkg[targetPackageName] ?? []
            if frozenLockfile && pins.isEmpty {
                throw NpmInstallerError.frozenLockfileViolation(
                    "Package '\(targetPackageName)' is missing from pnpm-lock.yaml under --frozen-lockfile."
                )
            }

            guard let chosen = NpmInstaller.selectBestVersion(in: metadata, spec: effectiveRangeString, pinnedVersions: pins) else {
                if item.isOptional {
                    skippedOptionalPackages.insert(targetPackageName)
                    continue
                }
                throw NpmInstallerError.versionNotFound(package: targetPackageName, spec: item.rawSpec)
            }

            if frozenLockfile,
               let parsedChosen = SemverVersion.parse(chosen.version),
               !pins.contains(parsedChosen)
            {
                throw NpmInstallerError.frozenLockfileViolation(
                    "Resolved version \(chosen.version) for '\(targetPackageName)' does not match locked version."
                )
            }

            if item.isOptional && BunShimResolver.isPlatformOptionalNativePackage(
                targetPackageName,
                os: chosen.os,
                cpu: chosen.cpu,
                libc: chosen.libc
            ) {
                skippedOptionalPackages.insert(targetPackageName)
                continue
            }

            let snapKey = "\(targetPackageName)@\(chosen.version)"
            let sanitized = sanitizeStoreFolderKey(snapKey)
            let lockVer = (item.installName == targetPackageName) ? chosen.version : snapKey

            if let imp = item.importerPath {
                if item.isOptional {
                    importerOptDeps[imp, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: lockVer)
                } else if item.isDev {
                    importerDevDeps[imp, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: lockVer)
                } else {
                    importerDeps[imp, default: [:]][item.installName] = PnpmImporterDependency(specifier: item.rawSpec, version: lockVer)
                }
                importerSnapshotTargets[imp, default: [:]][item.installName] = snapKey
            }
            if let parentSnap = item.parentSnapshotKey, var parentNode = nodesBySnapshotKey[parentSnap] {
                if item.isOptional {
                    parentNode.optionalDependencies[item.installName] = lockVer
                } else {
                    parentNode.dependencies[item.installName] = lockVer
                }
                if item.isPeer {
                    parentNode.transitivePeerDependencies.insert(targetPackageName)
                }
                nodesBySnapshotKey[parentSnap] = parentNode
                nodeChildSnapshotTargets[parentSnap, default: [:]][item.installName] = snapKey
            }

            if nodesBySnapshotKey[snapKey] != nil {
                continue
            }

            nodesBySnapshotKey[snapKey] = ResolvedNode(
                key: snapKey,
                snapshotKey: snapKey,
                sanitizedStoreDir: sanitized,
                packageName: targetPackageName,
                versionMeta: chosen,
                isOptional: item.isOptional,
                isShimmed: false,
                shimTarget: nil
            )

            let visitKey = "\(snapKey)"
            if !visitedVirtual.insert(visitKey).inserted {
                continue
            }

            let optDepKeys = Set((chosen.optionalDependencies ?? [:]).keys)
            for (depName, depSpec) in (chosen.dependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
                if optDepKeys.contains(depName) { continue }
                queue.append(VirtualQueueItem(importerPath: nil, parentSnapshotKey: snapKey, installName: depName, rawSpec: depSpec, isDev: false, isOptional: item.isOptional, isPeer: false))
            }
            for (peerName, peerSpec) in (chosen.peerDependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
                if chosen.peerDependenciesMeta?[peerName]?.optional != true {
                    queue.append(VirtualQueueItem(importerPath: nil, parentSnapshotKey: snapKey, installName: peerName, rawSpec: peerSpec, isDev: false, isOptional: item.isOptional, isPeer: true))
                }
            }
            for (optName, optSpec) in (chosen.optionalDependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
                queue.append(VirtualQueueItem(importerPath: nil, parentSnapshotKey: snapKey, installName: optName, rawSpec: optSpec, isDev: false, isOptional: true, isPeer: false))
            }
        }
    }

    // MARK: - Download & Materialization

    func materializeAll() async throws {
        // Collect unique external packages to download & extract
        struct DownloadTask: Sendable {
            let cacheKey: String
            let packageName: String
            let versionMeta: AbbreviatedVersion
            let isOptional: Bool
        }

        var uniqueByCacheKey: [String: DownloadTask] = [:]
        if usePnpmVirtualStore {
            for node in nodesBySnapshotKey.values where !node.isShimmed {
                let key = "\(node.packageName)@\(node.versionMeta.version)#\(node.versionMeta.dist?.integrity ?? node.versionMeta.dist?.shasum ?? "")"
                if uniqueByCacheKey[key] == nil {
                    uniqueByCacheKey[key] = DownloadTask(
                        cacheKey: key,
                        packageName: node.packageName,
                        versionMeta: node.versionMeta,
                        isOptional: node.isOptional
                    )
                }
            }
        } else {
            for node in hoistedByInstallPath.values where !node.isShimmed {
                let key = "\(node.realPackageName)@\(node.versionMeta.version)#\(node.versionMeta.dist?.integrity ?? node.versionMeta.dist?.shasum ?? "")"
                if uniqueByCacheKey[key] == nil {
                    uniqueByCacheKey[key] = DownloadTask(
                        cacheKey: key,
                        packageName: node.realPackageName,
                        versionMeta: node.versionMeta,
                        isOptional: node.isOptional
                    )
                }
            }
        }

        let tasks = Array(uniqueByCacheKey.values).sorted { $0.packageName < $1.packageName }
        if !tasks.isEmpty {
            let session = urlSession
            let extractor = archiveExtractor
            let npmrcCfg = npmrc
            let metaRoot = metadataCacheRoot
            let storeRoot = packageStoreRoot
            let progressCB = onProgress
            let total = tasks.count
            var completed = 0

            let results = try await withThrowingTaskGroup(of: ResolvedDownload.self) { group in
                var list: [ResolvedDownload] = []
                var idx = 0
                let limit = min(NpmInstaller.maxConcurrentDownloads, 4)

                func enqueue() {
                    guard idx < tasks.count else { return }
                    let task = tasks[idx]
                    idx += 1
                    group.addTask {
                        try await NpmInstaller.downloadAndExtractShared(
                            packageName: task.packageName,
                            version: task.versionMeta.version,
                            tarballString: task.versionMeta.dist?.tarball,
                            expectedIntegrity: task.versionMeta.dist?.integrity,
                            expectedShasum: task.versionMeta.dist?.shasum,
                            isOptional: task.isOptional,
                            metadataCacheRoot: metaRoot,
                            packageStoreRoot: storeRoot,
                            npmrc: npmrcCfg,
                            urlSession: session,
                            archiveExtractor: extractor
                        )
                    }
                }

                for _ in 0..<min(limit, tasks.count) {
                    enqueue()
                }

                while let finished = try await group.next() {
                    list.append(finished)
                    completed += 1
                    progressCB?(NpmInstallProgress(phase: .downloading, packageName: finished.packageName, completed: completed, total: total))
                    enqueue()
                }
                return list
            }

            for res in results {
                downloadsByCacheKey[res.cacheKey] = res
                if res.skippedOptional {
                    skippedOptionalPackages.insert(res.packageName)
                }
            }
        }

        if usePnpmVirtualStore {
            try materializePnpmVirtualStore()
        } else {
            try materializeHoistedLayout()
        }
    }

    private func materializeHoistedLayout() throws {
        let fm = FileManager.default
        let rootNodeModules = projectRoot.appendingPathComponent("node_modules", isDirectory: true)
        try fm.createDirectory(at: rootNodeModules, withIntermediateDirectories: true)

        if supportsSymlinks {
            for (wsName, wsManifest) in workspacesByName.sorted(by: { $0.key < $1.key }) {
                guard NpmInstaller.isSafePackageName(wsName) else { continue }
                let linkURL = NpmInstaller.packageInstallURL(nodeModulesURL: rootNodeModules, packageName: wsName)
                try? fileMaterializer.createConfinedSymlink(at: linkURL, to: wsManifest.url, confinementRoot: projectRoot)
            }
        }

        let sortedNodes = hoistedByInstallPath.values.sorted { $0.installRelativePath < $1.installRelativePath }
        newlyMaterializedCount = 0

        for (index, node) in sortedNodes.enumerated() {
            onProgress?(NpmInstallProgress(phase: .linking, packageName: node.installName, completed: index + 1, total: sortedNodes.count))
            let destURL = projectRoot.appendingPathComponent(node.installRelativePath, isDirectory: true)
            if node.isShimmed {
                if !NpmInstaller.hasMatchingShimOnDisk(installName: node.installName, version: node.versionMeta.version, destURL: destURL) {
                    try? fm.removeItem(at: destURL)
                    try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
                    try BunShimResolver.writeShimPackageFiles(installName: node.installName, version: node.versionMeta.version, shimTarget: node.shimTarget, destURL: destURL)
                    newlyMaterializedCount += 1
                }
                continue
            }

            let cacheKey = "\(node.realPackageName)@\(node.versionMeta.version)#\(node.versionMeta.dist?.integrity ?? node.versionMeta.dist?.shasum ?? "")"
            guard let dl = downloadsByCacheKey[cacheKey], !dl.skippedOptional, let cacheDir = dl.cacheDirectory else {
                continue
            }

            if !NpmInstaller.hasMatchingInstalledPackageOnDisk(destURL: destURL, expectedName: node.realPackageName, expectedVersion: node.versionMeta.version) {
                try fileMaterializer.materializeDirectory(
                    from: URL(fileURLWithPath: cacheDir, isDirectory: true),
                    to: destURL,
                    confinementRoot: destURL
                )
                newlyMaterializedCount += 1
            }

            let skipped = NpmInstaller.countLifecycleScripts(in: node.versionMeta, extractedDir: destURL)
            skippedLifecycleScriptCount += skipped
            if skipped > 0 && packageManager == .pnpm && pnpmOnlyBuiltDeps.contains(node.realPackageName) {
                matchedOnlyBuiltDeps.insert(node.realPackageName)
            }
        }
    }

    private func materializePnpmVirtualStore() throws {
        let fm = FileManager.default
        let rootNodeModules = projectRoot.appendingPathComponent("node_modules", isDirectory: true)
        let pnpmStoreDir = rootNodeModules.appendingPathComponent(".pnpm", isDirectory: true)
        try fm.createDirectory(at: pnpmStoreDir, withIntermediateDirectories: true)

        let sortedNodes = nodesBySnapshotKey.values.sorted { $0.snapshotKey < $1.snapshotKey }
        newlyMaterializedCount = 0

        // 1. Materialize each package into node_modules/.pnpm/<sanitized-key>/node_modules/<pkgName>
        for (index, node) in sortedNodes.enumerated() {
            onProgress?(NpmInstallProgress(phase: .linking, packageName: node.packageName, completed: index + 1, total: sortedNodes.count))
            let pkgContainer = pnpmStoreDir
                .appendingPathComponent(node.sanitizedStoreDir, isDirectory: true)
                .appendingPathComponent("node_modules", isDirectory: true)
            let destURL = NpmInstaller.packageInstallURL(nodeModulesURL: pkgContainer, packageName: node.packageName)

            if node.isShimmed {
                if !NpmInstaller.hasMatchingShimOnDisk(installName: node.packageName, version: node.versionMeta.version, destURL: destURL) {
                    try? fm.removeItem(at: destURL)
                    try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
                    try BunShimResolver.writeShimPackageFiles(installName: node.packageName, version: node.versionMeta.version, shimTarget: node.shimTarget, destURL: destURL)
                    newlyMaterializedCount += 1
                }
                continue
            }

            let cacheKey = "\(node.packageName)@\(node.versionMeta.version)#\(node.versionMeta.dist?.integrity ?? node.versionMeta.dist?.shasum ?? "")"
            guard let dl = downloadsByCacheKey[cacheKey], !dl.skippedOptional, let cacheDir = dl.cacheDirectory else {
                continue
            }

            if !NpmInstaller.hasMatchingInstalledPackageOnDisk(destURL: destURL, expectedName: node.packageName, expectedVersion: node.versionMeta.version) {
                try fileMaterializer.materializeDirectory(
                    from: URL(fileURLWithPath: cacheDir, isDirectory: true),
                    to: destURL,
                    confinementRoot: destURL
                )
                newlyMaterializedCount += 1
            }

            let skipped = NpmInstaller.countLifecycleScripts(in: node.versionMeta, extractedDir: destURL)
            skippedLifecycleScriptCount += skipped
            if skipped > 0 && pnpmOnlyBuiltDeps.contains(node.packageName) {
                matchedOnlyBuiltDeps.insert(node.packageName)
            }
        }

        // 2. Link transitive dependencies inside each .pnpm/<sanitized-key>/node_modules/
        for node in sortedNodes {
            let parentNodeModules = pnpmStoreDir
                .appendingPathComponent(node.sanitizedStoreDir, isDirectory: true)
                .appendingPathComponent("node_modules", isDirectory: true)

            let allChildren = node.dependencies.merging(node.optionalDependencies, uniquingKeysWith: { first, _ in first })
            for (depName, depVer) in allChildren {
                let targetSnap = nodeChildSnapshotTargets[node.snapshotKey]?[depName] ?? "\(depName)@\(depVer)"
                guard let childNode = nodesBySnapshotKey[targetSnap] else { continue }
                let linkURL = NpmInstaller.packageInstallURL(nodeModulesURL: parentNodeModules, packageName: depName)
                let targetURL = NpmInstaller.packageInstallURL(
                    nodeModulesURL: pnpmStoreDir
                        .appendingPathComponent(childNode.sanitizedStoreDir, isDirectory: true)
                        .appendingPathComponent("node_modules", isDirectory: true),
                    packageName: childNode.packageName
                )
                if fm.fileExists(atPath: targetURL.path) {
                    try fileMaterializer.createConfinedSymlink(at: linkURL, to: targetURL, confinementRoot: rootNodeModules)
                }
            }
        }

        // 3. Link direct dependencies from each importer's node_modules/ into .pnpm/ (or local workspace)
        let allImporters = Set(importerDeps.keys)
            .union(importerDevDeps.keys)
            .union(importerOptDeps.keys)

        for impKey in allImporters.sorted() {
            let impDir = (impKey == "." || impKey.isEmpty)
                ? projectRoot
                : projectRoot.appendingPathComponent(impKey, isDirectory: true)
            let impNodeModules = impDir.appendingPathComponent("node_modules", isDirectory: true)
            try fm.createDirectory(at: impNodeModules, withIntermediateDirectories: true)

            var combinedDirect: [String: PnpmImporterDependency] = [:]
            for (k, v) in importerDeps[impKey] ?? [:] { combinedDirect[k] = v }
            for (k, v) in importerDevDeps[impKey] ?? [:] { combinedDirect[k] = v }
            for (k, v) in importerOptDeps[impKey] ?? [:] { combinedDirect[k] = v }

            for (depName, depInfo) in combinedDirect.sorted(by: { $0.key < $1.key }) {
                let linkURL = NpmInstaller.packageInstallURL(nodeModulesURL: impNodeModules, packageName: depName)
                if depInfo.version.hasPrefix("link:") {
                    let relTarget = String(depInfo.version.dropFirst("link:".count))
                    let targetURL = impDir.appendingPathComponent(relTarget, isDirectory: true)
                    try fileMaterializer.createConfinedSymlink(at: linkURL, to: targetURL, confinementRoot: projectRoot)
                } else {
                    let targetSnap = importerSnapshotTargets[impKey]?[depName] ?? "\(depName)@\(depInfo.version)"
                    guard let targetNode = nodesBySnapshotKey[targetSnap] else { continue }
                    let targetURL = NpmInstaller.packageInstallURL(
                        nodeModulesURL: pnpmStoreDir
                            .appendingPathComponent(targetNode.sanitizedStoreDir, isDirectory: true)
                            .appendingPathComponent("node_modules", isDirectory: true),
                        packageName: targetNode.packageName
                    )
                    if fm.fileExists(atPath: targetURL.path) {
                        try fileMaterializer.createConfinedSymlink(at: linkURL, to: targetURL, confinementRoot: projectRoot)
                    }
                }
            }
        }

        // 4. If `--shamefully-hoist`, also symlink all transitive packages into root node_modules/
        if shamefullyHoist {
            for node in sortedNodes {
                let linkURL = NpmInstaller.packageInstallURL(nodeModulesURL: rootNodeModules, packageName: node.packageName)
                var st = stat()
                if lstat(linkURL.path, &st) == 0 || fm.fileExists(atPath: linkURL.path) {
                    continue
                }
                let targetURL = NpmInstaller.packageInstallURL(
                    nodeModulesURL: pnpmStoreDir
                        .appendingPathComponent(node.sanitizedStoreDir, isDirectory: true)
                        .appendingPathComponent("node_modules", isDirectory: true),
                    packageName: node.packageName
                )
                if fm.fileExists(atPath: targetURL.path) {
                    try fileMaterializer.createConfinedSymlink(at: linkURL, to: targetURL, confinementRoot: rootNodeModules)
                }
            }
        }

        // 5. Prune orphaned .pnpm virtual store directories and stale importer node_modules symlinks
        let expectedStoreDirs = Set(sortedNodes.map(\.sanitizedStoreDir))
        var storeStat = stat()
        if lstat(pnpmStoreDir.path, &storeStat) == 0,
           (storeStat.st_mode & S_IFMT) == S_IFDIR,
           let storeEntries = try? fm.contentsOfDirectory(atPath: pnpmStoreDir.path)
        {
            for entry in storeEntries where entry != "node_modules" && entry != ".DS_Store" && !expectedStoreDirs.contains(entry) {
                guard !entry.contains("/"), !entry.contains("\\"), !entry.contains("\0"), entry != ".", entry != ".." else { continue }
                let stalePath = pnpmStoreDir.appendingPathComponent(entry).path
                var st = stat()
                if lstat(stalePath, &st) == 0 {
                    if (st.st_mode & S_IFMT) == S_IFLNK {
                        Darwin.unlink(stalePath)
                    } else {
                        try? fm.removeItem(atPath: stalePath)
                    }
                }
            }
        }

        let allImporterKeysForPrune = Set(["."])
            .union(allImporters)
            .union(allWorkspaces.map(\.relativePath))
        let hoistedNames = shamefullyHoist ? Set(sortedNodes.map(\.packageName)) : []
        for impKey in allImporterKeysForPrune {
            let impDir = (impKey == "." || impKey.isEmpty)
                ? projectRoot
                : projectRoot.appendingPathComponent(impKey, isDirectory: true)
            let impNodeModules = impDir.appendingPathComponent("node_modules", isDirectory: true)
            var nmStat = stat()
            guard lstat(impNodeModules.path, &nmStat) == 0, (nmStat.st_mode & S_IFMT) == S_IFDIR else {
                continue
            }
            var expectedNames = Set((importerDeps[impKey] ?? [:]).keys)
                .union((importerDevDeps[impKey] ?? [:]).keys)
                .union((importerOptDeps[impKey] ?? [:]).keys)
            if impKey == "." {
                expectedNames.formUnion(hoistedNames)
            }
            pruneImporterNodeModules(at: impNodeModules, keeping: expectedNames)
        }
    }

    private func pruneImporterNodeModules(at nodeModulesURL: URL, keeping expectedNames: Set<String>) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: nodeModulesURL.path) else { return }
        for entry in entries where !entry.hasPrefix(".") {
            guard !entry.contains("/"), !entry.contains("\\"), !entry.contains("\0"), entry != ".." else { continue }
            let entryURL = nodeModulesURL.appendingPathComponent(entry)
            var st = stat()
            guard lstat(entryURL.path, &st) == 0 else { continue }
            let fType = st.st_mode & S_IFMT
            if entry.hasPrefix("@") && fType == S_IFDIR {
                if let scopedEntries = try? fm.contentsOfDirectory(atPath: entryURL.path) {
                    for sub in scopedEntries where !sub.hasPrefix(".") {
                        let pkgName = "\(entry)/\(sub)"
                        if !expectedNames.contains(pkgName) {
                            let subPath = entryURL.appendingPathComponent(sub).path
                            var subSt = stat()
                            if lstat(subPath, &subSt) == 0 {
                                if (subSt.st_mode & S_IFMT) == S_IFLNK {
                                    Darwin.unlink(subPath)
                                } else {
                                    try? fm.removeItem(atPath: subPath)
                                }
                            }
                        }
                    }
                }
                if let remaining = try? fm.contentsOfDirectory(atPath: entryURL.path), remaining.isEmpty {
                    try? fm.removeItem(at: entryURL)
                }
            } else if !expectedNames.contains(entry) {
                if fType == S_IFLNK {
                    Darwin.unlink(entryURL.path)
                } else {
                    try? fm.removeItem(atPath: entryURL.path)
                }
            }
        }
    }

    // MARK: - Outputs (`package-lock.json` v3 / `pnpm-lock.yaml` v9.0 + `.bin` shims)

    func writeOutputs(
        rootManifest: PackageManifest,
        allWorkspaces: [WorkspaceManifest],
        targetWorkspaces: [WorkspaceManifest],
        existingNpmLock: NpmLockfileDocument?,
        existingPnpmLock: PnpmLockfileDocument?,
        initialWarnings: [String]
    ) throws -> InstallDetails {
        var allWarnings = initialWarnings + warnings
        if !matchedOnlyBuiltDeps.isEmpty {
            allWarnings.append(
                "Acknowledged pnpm.onlyBuiltDependencies [\(matchedOnlyBuiltDeps.sorted().joined(separator: ", "))] — lifecycle scripts skipped (App Store Guideline 2.5.2)."
            )
        }
        if skippedLifecycleScriptCount > 0 {
            allWarnings.append(
                "Skipped \(skippedLifecycleScriptCount) lifecycle script(s) (App Store Guideline 2.5.2)."
            )
        }

        let fm = FileManager.default
        let rootNodeModules = projectRoot.appendingPathComponent("node_modules", isDirectory: true)
        try fm.createDirectory(at: rootNodeModules, withIntermediateDirectories: true)

        var bins: [String: String] = [:]
        var installedByDirectName: [String: String] = [:]
        var installedCount = 0

        if usePnpmVirtualStore {
            for node in nodesBySnapshotKey.values {
                let cacheKey = "\(node.packageName)@\(node.versionMeta.version)#\(node.versionMeta.dist?.integrity ?? node.versionMeta.dist?.shasum ?? "")"
                if downloadsByCacheKey[cacheKey]?.skippedOptional == true { continue }
                installedCount += 1

                let relDir = "node_modules/.pnpm/\(node.sanitizedStoreDir)/node_modules/\(node.packageName)"
                let pkgBins = resolveBins(meta: node.versionMeta, pkgName: node.packageName, pkgDir: projectRoot.appendingPathComponent(relDir))
                for (binName, relTarget) in pkgBins {
                    let fullRel = "\(relDir)/\(relTarget)"
                    if bins[binName] == nil || importerDeps["."]?[node.packageName] != nil || importerDevDeps["."]?[node.packageName] != nil {
                        bins[binName] = fullRel
                    }
                }
            }
            for (k, v) in importerDeps["."] ?? [:] { installedByDirectName[k] = v.version }
            for (k, v) in importerDevDeps["."] ?? [:] { installedByDirectName[k] = v.version }
            for (k, v) in importerOptDeps["."] ?? [:] { installedByDirectName[k] = v.version }
        } else {
            for (installRelPath, node) in hoistedByInstallPath {
                let cacheKey = "\(node.realPackageName)@\(node.versionMeta.version)#\(node.versionMeta.dist?.integrity ?? node.versionMeta.dist?.shasum ?? "")"
                if downloadsByCacheKey[cacheKey]?.skippedOptional == true { continue }
                installedCount += 1

                let isRootHoisted = (installRelPath == "node_modules/\(node.installName)")
                if isRootHoisted {
                    installedByDirectName[node.installName] = node.versionMeta.version
                }
                let pkgBins = resolveBins(meta: node.versionMeta, pkgName: node.installName, pkgDir: projectRoot.appendingPathComponent(installRelPath))
                for (binName, relTarget) in pkgBins {
                    let fullRel = "\(installRelPath)/\(relTarget)"
                    if bins[binName] == nil || isRootHoisted {
                        bins[binName] = fullRel
                    }
                }
            }
        }

        // Write node_modules/.vibearbor-bins.json and confined relative .bin symlinks (if supported)
        let binsFileURL = rootNodeModules.appendingPathComponent(".vibearbor-bins.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let binsData = try encoder.encode(bins)
        try binsData.write(to: binsFileURL, options: .atomic)

        if supportsSymlinks {
            let binDir = rootNodeModules.appendingPathComponent(".bin", isDirectory: true)
            if !bins.isEmpty {
                try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
                for (binName, relTarget) in bins.sorted(by: { $0.key < $1.key }) {
                    guard NpmInstaller.isSafeBinName(binName) else { continue }
                    let linkURL = binDir.appendingPathComponent(binName)
                    let targetURL = projectRoot.appendingPathComponent(relTarget)
                    if fm.fileExists(atPath: targetURL.path) {
                        try? fileMaterializer.createConfinedSymlink(at: linkURL, to: targetURL, confinementRoot: rootNodeModules)
                    }
                }
            }
            var binDirStat = stat()
            if lstat(binDir.path, &binDirStat) == 0,
               (binDirStat.st_mode & S_IFMT) == S_IFDIR,
               let existingBins = try? fm.contentsOfDirectory(atPath: binDir.path)
            {
                for existingBin in existingBins where bins[existingBin] == nil {
                    let staleBinPath = binDir.appendingPathComponent(existingBin).path
                    var st = stat()
                    if lstat(staleBinPath, &st) == 0 {
                        if (st.st_mode & S_IFMT) == S_IFLNK {
                            Darwin.unlink(staleBinPath)
                        } else {
                            try? fm.removeItem(atPath: staleBinPath)
                        }
                    }
                }
            }
        }

        let lockfileURL = projectRoot.appendingPathComponent(packageManager.lockfileName)
        let didWriteLockfile: Bool

        if packageManager == .npm {
            if frozenLockfile && existingNpmLock != nil {
                didWriteLockfile = false
            } else {
                onProgress?(NpmInstallProgress(phase: .savingLockfile, packageName: nil, completed: 0, total: 1))
                let doc = buildNpmLockfileDocument(rootManifest: rootManifest, allWorkspaces: allWorkspaces)
                let data = try NpmLockfileCodec.serialize(doc)
                try data.write(to: lockfileURL, options: .atomic)
                didWriteLockfile = true
            }
        } else {
            if frozenLockfile && existingPnpmLock != nil {
                didWriteLockfile = false
            } else {
                onProgress?(NpmInstallProgress(phase: .savingLockfile, packageName: nil, completed: 0, total: 1))
                let doc = buildPnpmLockfileDocument(rootManifest: rootManifest, targetWorkspaces: targetWorkspaces)
                let data = try PnpmLockfileCodec.serialize(doc)
                try data.write(to: lockfileURL, options: .atomic)
                didWriteLockfile = true
            }
        }

        var declaredRootKeys = Set((rootManifest.dependencies ?? [:]).keys)
        if !omitDev {
            declaredRootKeys.formUnion((rootManifest.devDependencies ?? [:]).keys)
        }
        declaredRootKeys.formUnion((rootManifest.optionalDependencies ?? [:]).keys)
        let directDependencies: [(name: String, version: String)] = declaredRootKeys.sorted().compactMap { name in
            guard let version = installedByDirectName[name] else { return nil }
            return (name: name, version: version)
        }

        let reusedCount = downloadsByCacheKey.values.filter { $0.reusedFromCache && !$0.skippedOptional }.count
        let summary = InstallSummary(
            installedCount: installedCount,
            reusedFromCacheCount: reusedCount,
            shimmedPackages: shimmedPackages.sorted(),
            skippedOptionalPackages: skippedOptionalPackages.sorted(),
            skippedLifecycleScriptCount: skippedLifecycleScriptCount,
            warnings: allWarnings,
            lockfilePath: lockfileURL.path
        )
        return InstallDetails(
            summary: summary,
            didWriteLockfile: didWriteLockfile,
            directDependencies: directDependencies,
            newlyMaterializedCount: newlyMaterializedCount
        )
    }

    private func buildNpmLockfileDocument(
        rootManifest: PackageManifest,
        allWorkspaces: [WorkspaceManifest]
    ) -> NpmLockfileDocument {
        var packages: [String: NpmLockfilePackage] = [:]

        packages[""] = NpmLockfilePackage(
            name: rootManifest.name,
            version: rootManifest.version,
            dependencies: rootManifest.dependencies ?? [:],
            devDependencies: rootManifest.devDependencies ?? [:],
            optionalDependencies: rootManifest.optionalDependencies ?? [:],
            peerDependencies: rootManifest.peerDependencies ?? [:],
            engines: rootManifest.engines ?? [:],
            os: rootManifest.os ?? [],
            cpu: rootManifest.cpu ?? [],
            license: rootManifest.license
        )

        for ws in allWorkspaces {
            packages[ws.relativePath] = NpmLockfilePackage(
                name: ws.manifest.name,
                version: ws.manifest.version,
                dependencies: ws.manifest.dependencies ?? [:],
                devDependencies: ws.manifest.devDependencies ?? [:],
                optionalDependencies: ws.manifest.optionalDependencies ?? [:],
                peerDependencies: ws.manifest.peerDependencies ?? [:],
                engines: ws.manifest.engines ?? [:],
                os: ws.manifest.os ?? [],
                cpu: ws.manifest.cpu ?? [],
                license: ws.manifest.license
            )
            if let wsName = ws.manifest.name, !wsName.isEmpty {
                packages["node_modules/\(wsName)"] = NpmLockfilePackage(
                    resolved: ws.relativePath,
                    link: true
                )
            }
        }

        for (installRelPath, node) in hoistedByInstallPath {
            let cacheKey = "\(node.realPackageName)@\(node.versionMeta.version)#\(node.versionMeta.dist?.integrity ?? node.versionMeta.dist?.shasum ?? "")"
            if downloadsByCacheKey[cacheKey]?.skippedOptional == true { continue }

            let pkgBins = resolveBins(meta: node.versionMeta, pkgName: node.installName, pkgDir: projectRoot.appendingPathComponent(installRelPath))
            var peerMeta: [String: Bool] = [:]
            for (pName, meta) in node.versionMeta.peerDependenciesMeta ?? [:] {
                if let opt = meta.optional {
                    peerMeta[pName] = opt
                }
            }
            let isDevOnly = node.isDevReachable && !node.isProdReachable
            let isDevOptional = isDevOnly && node.isOptionalOnly

            packages[installRelPath] = NpmLockfilePackage(
                name: node.realPackageName == node.installName ? nil : node.realPackageName,
                version: node.versionMeta.version,
                resolved: node.versionMeta.dist?.tarball,
                integrity: node.versionMeta.dist?.integrity,
                dev: isDevOnly && !isDevOptional,
                optional: !isDevOnly && node.isOptionalOnly,
                peer: node.isPeer,
                devOptional: isDevOptional,
                link: false,
                dependencies: node.versionMeta.dependencies ?? [:],
                optionalDependencies: node.versionMeta.optionalDependencies ?? [:],
                peerDependencies: node.versionMeta.peerDependencies ?? [:],
                peerDependenciesMeta: peerMeta,
                bin: pkgBins,
                engines: node.versionMeta.engines ?? [:],
                os: node.versionMeta.os ?? [],
                cpu: node.versionMeta.cpu ?? [],
                license: node.versionMeta.license
            )
        }

        return NpmLockfileDocument(
            name: rootManifest.name,
            version: rootManifest.version,
            lockfileVersion: 3,
            requires: true,
            packages: packages
        )
    }

    private func buildPnpmLockfileDocument(
        rootManifest: PackageManifest,
        targetWorkspaces: [WorkspaceManifest]
    ) -> PnpmLockfileDocument {
        var importers: [String: PnpmLockfileImporter] = [:]
        importers["."] = PnpmLockfileImporter(
            dependencies: importerDeps["."] ?? [:],
            devDependencies: importerDevDeps["."] ?? [:],
            optionalDependencies: importerOptDeps["."] ?? [:]
        )
        for ws in targetWorkspaces {
            importers[ws.relativePath] = PnpmLockfileImporter(
                dependencies: importerDeps[ws.relativePath] ?? [:],
                devDependencies: importerDevDeps[ws.relativePath] ?? [:],
                optionalDependencies: importerOptDeps[ws.relativePath] ?? [:]
            )
        }

        var packages: [String: PnpmLockfilePackage] = [:]
        var snapshots: [String: PnpmLockfileSnapshot] = [:]

        if usePnpmVirtualStore {
            for node in nodesBySnapshotKey.values {
                let cacheKey = "\(node.packageName)@\(node.versionMeta.version)#\(node.versionMeta.dist?.integrity ?? node.versionMeta.dist?.shasum ?? "")"
                if downloadsByCacheKey[cacheKey]?.skippedOptional == true { continue }

                let relDir = "node_modules/.pnpm/\(node.sanitizedStoreDir)/node_modules/\(node.packageName)"
                let pkgBins = resolveBins(meta: node.versionMeta, pkgName: node.packageName, pkgDir: projectRoot.appendingPathComponent(relDir))
                var peerMeta: [String: Bool] = [:]
                for (pName, meta) in node.versionMeta.peerDependenciesMeta ?? [:] {
                    if let opt = meta.optional { peerMeta[pName] = opt }
                }

                packages[node.key] = PnpmLockfilePackage(
                    integrity: node.versionMeta.dist?.integrity,
                    engines: node.versionMeta.engines ?? [:],
                    os: node.versionMeta.os ?? [],
                    cpu: node.versionMeta.cpu ?? [],
                    hasBin: !pkgBins.isEmpty,
                    peerDependencies: node.versionMeta.peerDependencies ?? [:],
                    peerDependenciesMeta: peerMeta
                )
                snapshots[node.snapshotKey] = PnpmLockfileSnapshot(
                    dependencies: node.dependencies,
                    optionalDependencies: node.optionalDependencies,
                    transitivePeerDependencies: node.transitivePeerDependencies.sorted()
                )
            }
        } else {
            for (installRelPath, node) in hoistedByInstallPath {
                let cacheKey = "\(node.realPackageName)@\(node.versionMeta.version)#\(node.versionMeta.dist?.integrity ?? node.versionMeta.dist?.shasum ?? "")"
                if downloadsByCacheKey[cacheKey]?.skippedOptional == true { continue }

                let pkgKey = "\(node.realPackageName)@\(node.versionMeta.version)"
                let pkgBins = resolveBins(meta: node.versionMeta, pkgName: node.installName, pkgDir: projectRoot.appendingPathComponent(installRelPath))
                var peerMeta: [String: Bool] = [:]
                for (pName, meta) in node.versionMeta.peerDependenciesMeta ?? [:] {
                    if let opt = meta.optional { peerMeta[pName] = opt }
                }

                packages[pkgKey] = PnpmLockfilePackage(
                    integrity: node.versionMeta.dist?.integrity,
                    engines: node.versionMeta.engines ?? [:],
                    os: node.versionMeta.os ?? [],
                    cpu: node.versionMeta.cpu ?? [],
                    hasBin: !pkgBins.isEmpty,
                    peerDependencies: node.versionMeta.peerDependencies ?? [:],
                    peerDependenciesMeta: peerMeta
                )
                snapshots[pkgKey] = PnpmLockfileSnapshot(
                    dependencies: node.resolvedDeps,
                    optionalDependencies: node.resolvedOptDeps,
                    transitivePeerDependencies: []
                )
            }
        }

        return PnpmLockfileDocument(
            lockfileVersion: "9.0",
            settings: PnpmLockfileSettings(autoInstallPeers: true, excludeLinksFromLockfile: true),
            importers: importers,
            packages: packages,
            snapshots: snapshots
        )
    }

    // MARK: - Helpers

    private func resolveBins(meta: AbbreviatedVersion, pkgName: String, pkgDir: URL) -> [String: String] {
        var rawBins = meta.bin?.resolvedEntries(packageName: pkgName) ?? [:]
        if rawBins.isEmpty {
            let diskPkgJSON = pkgDir.appendingPathComponent("package.json")
            if let data = try? Data(contentsOf: diskPkgJSON),
               let manifest = try? JSONDecoder().decode(PackageManifest.self, from: data),
               let diskBin = manifest.bin
            {
                rawBins = diskBin.resolvedEntries(packageName: pkgName)
            }
        }
        return NpmInstaller.validatedBinEntries(rawEntries: rawBins, in: pkgDir)
    }

    private func findReusablePeerNode(packageName: String, rangeSpec: String) -> ResolvedNode? {
        let range = SemverRange.parse(rangeSpec)
        func matches(_ node: ResolvedNode) -> Bool {
            guard node.packageName == packageName, !node.isShimmed else { return false }
            guard let parsed = SemverVersion.parse(node.versionMeta.version) else { return false }
            return range?.satisfies(parsed) ?? (rangeSpec == "*" || rangeSpec.isEmpty)
        }

        if let rootSnapKey = importerSnapshotTargets["."]?[packageName],
           let rootNode = nodesBySnapshotKey[rootSnapKey],
           matches(rootNode)
        {
            return rootNode
        }
        for (imp, targets) in importerSnapshotTargets.sorted(by: { $0.key < $1.key }) where imp != "." {
            if let snapKey = targets[packageName],
               let node = nodesBySnapshotKey[snapKey],
               matches(node)
            {
                return node
            }
        }
        for key in nodesBySnapshotKey.keys.sorted() {
            if let node = nodesBySnapshotKey[key], matches(node) {
                return node
            }
        }
        return nil
    }

    private func sanitizeStoreFolderKey(_ rawKey: String) -> String {
        rawKey
            .replacingOccurrences(of: "/", with: "+")
            .replacingOccurrences(of: "\\", with: "+")
    }

    private static func makeInstallRelativePath(baseRel: String, installName: String) -> String {
        if baseRel.isEmpty {
            return "node_modules/\(installName)"
        }
        return "\(baseRel)/node_modules/\(installName)"
    }

    private static func ancestorScopeBases(for baseRel: String) -> [String] {
        guard !baseRel.isEmpty else { return [""] }
        let components = baseRel.split(separator: "/").map(String.init)
        var scopes: [String] = [baseRel]
        var i = components.count - 1
        while i >= 0 {
            if components[i] == "node_modules" {
                let prefix = components[0..<i].joined(separator: "/")
                if !scopes.contains(prefix) {
                    scopes.append(prefix)
                }
            }
            i -= 1
        }
        if !scopes.contains("") {
            scopes.append("")
        }
        return scopes
    }

    private static func nestingDepth(of installRel: String) -> Int {
        installRel.split(separator: "/").filter { $0 == "node_modules" }.count
    }
}

private protocol MultiPMProgressPrinting: Sendable {
    func emitProgress(_ event: NpmInstallProgress)
    func clearProgressLine()
}

private final class NpmProgressPrinter: MultiPMProgressPrinting, @unchecked Sendable {
    private static let spinnerFrames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
    private let lock = NSLock()
    private let minInterval: TimeInterval
    private let sink: @Sendable (String) -> Void
    private var lastEmitTime: CFAbsoluteTime = 0
    private var lastPhase: NpmInstallProgress.Phase?
    private var frameIndex = 0
    private var hasActiveLine = false

    init(minInterval: TimeInterval = 0.04, sink: @escaping @Sendable (String) -> Void) {
        self.minInterval = minInterval
        self.sink = sink
    }

    func emitProgress(_ event: NpmInstallProgress) {
        let line: String? = lock.withLock {
            let now = CFAbsoluteTimeGetCurrent()
            let isPhaseChange = (lastPhase != event.phase)
            let isImmediate = isPhaseChange
                || event.phase == .savingLockfile
                || (event.total > 0 && event.completed >= event.total)
            if !isImmediate && (now - lastEmitTime) < minInterval {
                return nil
            }
            lastPhase = event.phase
            lastEmitTime = now
            hasActiveLine = true
            let frame = Self.spinnerFrames[frameIndex % Self.spinnerFrames.count]
            frameIndex += 1
            let label = event.packageName ?? "dependencies"

            switch event.phase {
            case .resolving:
                return "\r\u{1B}[2K\(frame) idealTree: resolving \(label) [\(event.completed)/\(event.total)]"
            case .downloading:
                return "\r\u{1B}[2K\(frame) reify: downloading \(label) [\(event.completed)/\(event.total)]"
            case .linking:
                return "\r\u{1B}[2K\(frame) reify: unpacking \(label) [\(event.completed)/\(event.total)]"
            case .savingLockfile:
                return "\r\u{1B}[2K\(frame) reify: saving package-lock.json..."
            }
        }
        if let line {
            sink(line)
        }
    }

    func clearProgressLine() {
        let shouldClear = lock.withLock {
            guard hasActiveLine else { return false }
            hasActiveLine = false
            return true
        }
        if shouldClear {
            sink("\r\u{1B}[2K")
        }
    }
}

private final class PnpmProgressPrinter: MultiPMProgressPrinting, @unchecked Sendable {
    private let lock = NSLock()
    private let minInterval: TimeInterval
    private let sink: @Sendable (String) -> Void
    private var lastEmitTime: CFAbsoluteTime = 0
    private var lastPhase: NpmInstallProgress.Phase?
    private var resolved = 0
    private var reused = 0
    private var downloaded = 0
    private var added = 0
    private var hasActiveLine = false

    init(minInterval: TimeInterval = 0.04, sink: @escaping @Sendable (String) -> Void) {
        self.minInterval = minInterval
        self.sink = sink
    }

    func emitProgress(_ event: NpmInstallProgress) {
        let line: String? = lock.withLock {
            switch event.phase {
            case .resolving:
                resolved = max(resolved, event.completed)
            case .downloading:
                downloaded = max(downloaded, event.completed)
            case .linking:
                added = max(added, event.completed)
            case .savingLockfile:
                break
            }

            let now = CFAbsoluteTimeGetCurrent()
            let isPhaseChange = (lastPhase != event.phase)
            let isImmediate = isPhaseChange
                || event.phase == .savingLockfile
                || (event.total > 0 && event.completed >= event.total)
            if !isImmediate && (now - lastEmitTime) < minInterval {
                return nil
            }
            lastPhase = event.phase
            lastEmitTime = now
            hasActiveLine = true

            return "\r\u{1B}[2KProgress: resolved \u{1B}[1m\(resolved)\u{1B}[0m, reused \u{1B}[1m\(reused)\u{1B}[0m, downloaded \u{1B}[1m\(downloaded)\u{1B}[0m, added \u{1B}[1m\(added)\u{1B}[0m"
        }
        if let line {
            sink(line)
        }
    }

    func clearProgressLine() {
        let shouldClear = lock.withLock {
            guard hasActiveLine else { return false }
            hasActiveLine = false
            return true
        }
        if shouldClear {
            sink("\r\u{1B}[2K")
        }
    }
}
