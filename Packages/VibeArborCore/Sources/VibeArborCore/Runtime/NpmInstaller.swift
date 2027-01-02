import CryptoKit
import Darwin
import Foundation
#if os(iOS) && canImport(os)
import os
#endif
import VibeArborContracts

/// Options controlling `NpmInstaller.install`.
public struct NpmInstallOptions: Sendable, Equatable {
    public var frozenLockfile: Bool
    public var production: Bool
    public var env: [String: String]
    public var packageManager: PackageManagerKind
    public var shamefullyHoist: Bool
    public var nodeLinkerHoisted: Bool
    public var omitDev: Bool
    public var ignoreScripts: Bool
    public var filter: String?
    public var recursive: Bool
    public var saveDev: Bool
    public var saveExact: Bool
    public var saveOptional: Bool
    public var savePeer: Bool
    public var sharedStoreRoot: String?
    public var cleanInstall: Bool
    public var ignoreLockPins: Bool

    public init(
        frozenLockfile: Bool = false,
        production: Bool = false,
        env: [String: String] = [:],
        packageManager: PackageManagerKind = .bun,
        shamefullyHoist: Bool = false,
        nodeLinkerHoisted: Bool = false,
        omitDev: Bool = false,
        ignoreScripts: Bool = true,
        filter: String? = nil,
        recursive: Bool = false,
        saveDev: Bool = false,
        saveExact: Bool = false,
        saveOptional: Bool = false,
        savePeer: Bool = false,
        sharedStoreRoot: String? = nil,
        cleanInstall: Bool = false,
        ignoreLockPins: Bool = false
    ) {
        self.frozenLockfile = frozenLockfile
        self.production = production
        self.env = env
        self.packageManager = packageManager
        self.shamefullyHoist = shamefullyHoist
        self.nodeLinkerHoisted = nodeLinkerHoisted
        self.omitDev = omitDev
        self.ignoreScripts = ignoreScripts
        self.filter = filter
        self.recursive = recursive
        self.saveDev = saveDev
        self.saveExact = saveExact
        self.saveOptional = saveOptional
        self.savePeer = savePeer
        self.sharedStoreRoot = sharedStoreRoot
        self.cleanInstall = cleanInstall
        self.ignoreLockPins = ignoreLockPins
    }
}

/// Errors thrown by `NpmInstaller` during resolution, verification, extraction, or lockfile checks.
public enum NpmInstallerError: Error, LocalizedError, Sendable, Equatable {
    case invalidProjectDirectory(String)
    case packageJSONNotFound(String)
    case invalidPackageJSON(String)
    case invalidPackageName(String)
    case insecureRegistryURL(String)
    case unsafeTarballURL(String)
    case registryHTTPError(package: String, statusCode: Int)
    case versionNotFound(package: String, spec: String)
    case integrityMismatch(package: String, expected: String, actual: String)
    case missingIntegrity(package: String)
    case blockedNativeBinary(package: String, files: [String], reason: String)
    case extractionFailed(package: String, reason: String)
    case frozenLockfileViolation(String)
    case downloadFailed(url: String, reason: String)
    case maxNestingDepthExceeded(package: String, depth: Int)

    public var errorDescription: String? {
        switch self {
        case let .invalidProjectDirectory(path):
            return "Invalid project directory '\(path)'."
        case let .packageJSONNotFound(path):
            return "package.json not found at '\(path)'."
        case let .invalidPackageJSON(reason):
            return "Invalid package.json: \(reason)"
        case let .invalidPackageName(name):
            return "Invalid or unsafe package name '\(name)'."
        case let .insecureRegistryURL(url):
            return "Insecure or disallowed registry URL '\(url)': HTTPS public registry is required."
        case let .unsafeTarballURL(url):
            return "Blocked unsafe tarball URL '\(url)': HTTPS public host is required."
        case let .registryHTTPError(package, statusCode):
            return "Registry returned HTTP \(statusCode) for package '\(package)'."
        case let .versionNotFound(package, spec):
            return "No matching version found for '\(package)' satisfying '\(spec)'."
        case let .integrityMismatch(package, expected, actual):
            return "SHA-512 SRI integrity mismatch for '\(package)': expected '\(expected)', got '\(actual)'."
        case let .missingIntegrity(package):
            return "Missing tarball integrity metadata for '\(package)'."
        case let .blockedNativeBinary(package, files, reason):
            let fileList = files.isEmpty ? package : files.joined(separator: ", ")
            return "Blocked native binary in '\(package)' [\(fileList)]: \(reason)"
        case let .extractionFailed(package, reason):
            return "Failed to extract '\(package)': \(reason)"
        case let .frozenLockfileViolation(reason):
            return "Frozen lockfile violation: \(reason)"
        case let .downloadFailed(url, reason):
            return "Failed to download '\(url)': \(reason)"
        case let .maxNestingDepthExceeded(package, depth):
            return "Dependency nesting depth (\(depth)) exceeded maximum (\(NpmInstaller.maxNestingDepth)) while resolving '\(package)'."
        }
    }
}

/// Progress phases reported during `bun install` / `bun add` / `bun remove`.
public struct NpmInstallProgress: Sendable, Equatable {
    public enum Phase: String, Sendable, Equatable {
        case resolving
        case downloading
        case linking
        case savingLockfile
    }

    public let phase: Phase
    public let packageName: String?
    public let completed: Int
    public let total: Int

    public init(
        phase: Phase,
        packageName: String? = nil,
        completed: Int = 0,
        total: Int = 0
    ) {
        self.phase = phase
        self.packageName = packageName
        self.completed = completed
        self.total = total
    }
}

/// App Store Guideline 2.5.2-compliant npm package installer for iPadOS.
/// - Enforces HTTPS-only registries & tarballs (blocking private/loopback IPs),
/// - Verifies SHA-512 SRI digests with `CryptoKit.SHA512`,
/// - Unpacks via `PackageArchiveExtracting` into a content-addressed global cache,
/// - Materializes `node_modules/` via `Darwin.clonefile()` APFS CoW,
/// - Never executes lifecycle scripts (`preinstall`/`install`/`postinstall`/`prepare`/`prepublish`).
public final class NpmInstaller: Sendable {
    public static let defaultRegistryURL = "https://registry.npmjs.org"
    public static let maxConcurrentDownloads = 6
    public static let maxNestingDepth = 16
    public static let maxCompressedTarballBytes: Int64 = 100 * 1024 * 1024

    static let lifecycleScriptNames: Set<String> = [
        "preinstall",
        "install",
        "postinstall",
        "prepare",
        "prepublish",
        "prepublishOnly",
    ]

    public let urlSession: URLSession
    public let archiveExtractor: any PackageArchiveExtracting
    public let cacheRoot: String
    public let fileMaterializer: FileMaterializer

    public init(
        urlSession: URLSession = NpmInstaller.makeDefaultURLSession(),
        archiveExtractor: any PackageArchiveExtracting = NoOpPackageArchiveExtractor(),
        cacheRoot: String? = nil,
        fileMaterializer: FileMaterializer = FileMaterializer()
    ) {
        self.urlSession = urlSession
        self.archiveExtractor = archiveExtractor
        self.fileMaterializer = fileMaterializer
        if let cacheRoot, !cacheRoot.isEmpty {
            self.cacheRoot = cacheRoot
        } else {
            self.cacheRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("vibearbor-npm-cache", isDirectory: true)
                .path
        }
    }

    public static func makeDefaultURLSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        config.httpMaximumConnectionsPerHost = maxConcurrentDownloads
        return URLSession(
            configuration: config,
            delegate: SafeRedirectDelegate(isTarball: false),
            delegateQueue: nil
        )
    }

    // MARK: - Public Operations

    /// Installs dependencies declared in `<projectDir>/package.json` (plus any configured monorepo `workspaces`).
    public func install(
        projectDir: String,
        options: NpmInstallOptions = NpmInstallOptions(),
        onProgress: (@Sendable (NpmInstallProgress) -> Void)? = nil
    ) async throws -> InstallSummary {
        try await installWithDetails(projectDir: projectDir, options: options, onProgress: onProgress).summary
    }

    func installWithDetails(
        projectDir: String,
        options: NpmInstallOptions = NpmInstallOptions(),
        onProgress: (@Sendable (NpmInstallProgress) -> Void)? = nil
    ) async throws -> InstallDetails {
        if options.packageManager != .bun {
            return try await installMultiPMWithDetails(
                projectDir: projectDir,
                options: options,
                onProgress: onProgress
            )
        }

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

        var warnings: [String] = []
        let (existingLockfile, loadedLockPins) = try Self.loadExistingLockfile(
            projectDir: rootURL.path,
            frozenLockfile: options.frozenLockfile,
            warnings: &warnings
        )
        let lockPins = options.ignoreLockPins
            ? LockPins(hasLockfile: false, versionsByPackage: [:])
            : loadedLockPins

        let workspaces = try Self.discoverWorkspaces(
            rootURL: rootURL,
            rootManifest: rootManifest,
            warnings: &warnings
        )
        var workspaceMap: [String: String] = [:]
        var workspaceNameByPath: [String: String] = [:]
        var workspacesByName: [String: WorkspaceManifest] = [:]
        for ws in workspaces {
            if let name = ws.manifest.name, !name.isEmpty {
                workspaceMap[name] = ws.relativePath
                workspaceNameByPath[ws.relativePath] = name
                workspacesByName[name] = ws
            }
        }

        func makeLockWorkspace(from manifest: PackageManifest) -> BunLockfileWorkspace {
            BunLockfileWorkspace(
                name: manifest.name,
                version: manifest.version,
                dependencies: manifest.dependencies ?? [:],
                devDependencies: manifest.devDependencies ?? [:],
                optionalDependencies: manifest.optionalDependencies ?? [:],
                peerDependencies: manifest.peerDependencies ?? [:]
            )
        }

        var currentWorkspaces: [String: BunLockfileWorkspace] = [
            "": makeLockWorkspace(from: rootManifest),
        ]
        for ws in workspaces {
            currentWorkspaces[ws.relativePath] = makeLockWorkspace(from: ws.manifest)
        }

        if options.frozenLockfile, let existingLockfile, existingLockfile.hasWorkspacesSection {
            let keysMatch = Set(existingLockfile.workspaces.keys) == Set(currentWorkspaces.keys)
            let depsMatch = keysMatch && currentWorkspaces.allSatisfy { wsKey, ws in
                existingLockfile.workspaces[wsKey]?.matchesDeclaredDependencies(of: ws) == true
            }
            if !depsMatch {
                throw NpmInstallerError.frozenLockfileViolation(
                    "bun.lock is out of date with package.json under --frozen-lockfile."
                )
            }
        }

        let effectiveProduction = options.production || options.omitDev
        let sessionState = InstallSessionState(
            projectRoot: rootURL,
            cacheRoot: storeRoots.metadataCacheRoot,
            packageStoreRoot: storeRoots.packageStoreRoot,
            npmrc: npmrc,
            urlSession: urlSession,
            archiveExtractor: archiveExtractor,
            fileMaterializer: fileMaterializer,
            lockPins: lockPins,
            existingLockfile: existingLockfile,
            workspacesByName: workspacesByName,
            frozenLockfile: options.frozenLockfile,
            production: effectiveProduction,
            onProgress: onProgress
        )

        try await sessionState.resolveProject(rootManifest: rootManifest, workspaces: workspaces)
        await sessionState.clearMetadataMemoryCache()
        try await sessionState.materializeAll()

        return try await sessionState.writeOutputs(
            rootManifest: rootManifest,
            workspaceMap: workspaceMap,
            workspaceNameByPath: workspaceNameByPath,
            currentWorkspaces: currentWorkspaces,
            initialWarnings: warnings
        )
    }

    /// Adds one or more package specs (e.g. `zod`, `zod@^3.23.0`) to `package.json` and runs `install`.
    public func add(
        packages: [String],
        projectDir: String,
        dev: Bool = false,
        exact: Bool = false,
        options: NpmInstallOptions = NpmInstallOptions(),
        onProgress: (@Sendable (NpmInstallProgress) -> Void)? = nil
    ) async throws -> InstallSummary {
        try await addWithDetails(
            packages: packages,
            projectDir: projectDir,
            dev: dev,
            exact: exact,
            options: options,
            onProgress: onProgress
        ).summary
    }

    func addWithDetails(
        packages: [String],
        projectDir: String,
        dev: Bool = false,
        exact: Bool = false,
        options: NpmInstallOptions = NpmInstallOptions(),
        onProgress: (@Sendable (NpmInstallProgress) -> Void)? = nil
    ) async throws -> InstallDetails {
        guard !packages.isEmpty else {
            return try await installWithDetails(projectDir: projectDir, options: options, onProgress: onProgress)
        }

        let rootURL = URL(fileURLWithPath: projectDir, isDirectory: true).standardizedFileURL
        let targetManifestURL = try Self.resolveTargetManifestURL(rootURL: rootURL, options: options)
        guard FileManager.default.fileExists(atPath: targetManifestURL.path) else {
            throw NpmInstallerError.packageJSONNotFound(targetManifestURL.path)
        }

        var jsonDict = try Self.loadRawJSONObject(at: targetManifestURL)
        let storeRoots = Self.resolveStoreRoots(defaultRoot: cacheRoot, options: options)
        let npmrc = try Self.loadNpmrcConfig(projectDir: rootURL.path, env: options.env)
        let fetcher = RegistryMetadataClient(
            cacheRoot: storeRoots.metadataCacheRoot,
            npmrc: npmrc,
            urlSession: urlSession
        )

        let depKey: String
        if options.saveOptional {
            depKey = "optionalDependencies"
        } else if options.savePeer {
            depKey = "peerDependencies"
        } else if dev || options.saveDev {
            depKey = "devDependencies"
        } else {
            depKey = "dependencies"
        }
        let useExact = exact || options.saveExact
        var targetDeps = (jsonDict[depKey] as? [String: String]) ?? [:]
        var requestedNames: [String] = []
        var fallbackVersions: [String: String] = [:]

        for (index, rawSpec) in packages.enumerated() {
            let (pkgName, requestedRange) = try Self.parseAddArgument(rawSpec)
            guard Self.isSafePackageName(pkgName) else {
                throw NpmInstallerError.invalidPackageName(pkgName)
            }
            requestedNames.append(pkgName)
            onProgress?(NpmInstallProgress(
                phase: .resolving,
                packageName: pkgName,
                completed: index + 1,
                total: packages.count
            ))

            if let shimInfo = BunShimResolver.isBuildTimeShimmedOrSkippedPackage(pkgName) {
                if let rewrite = BunShimResolver.rewriteTable[pkgName], rewrite.replacementPackage == "bun:sqlite" {
                    targetDeps[pkgName] = requestedRange ?? "*"
                    fallbackVersions[pkgName] = "0.0.0-builtin"
                    continue
                }
                if shimInfo.skipped {
                    targetDeps[pkgName] = requestedRange ?? "*"
                    continue
                }
            }

            if BunShimResolver.isBlockedNativeAddon(filename: pkgName) {
                throw NpmInstallerError.blockedNativeBinary(
                    package: pkgName,
                    files: [pkgName],
                    reason: BunShimResolver.nativeAddonErrorMessage(for: pkgName)
                )
            }

            let metadata = try await fetcher.fetchMetadata(for: pkgName)
            let chosenVersion: String
            if let requestedRange, !requestedRange.isEmpty {
                if let matched = Self.selectBestVersion(in: metadata, spec: requestedRange) {
                    chosenVersion = matched.version
                } else {
                    throw NpmInstallerError.versionNotFound(package: pkgName, spec: requestedRange)
                }
                targetDeps[pkgName] = useExact ? chosenVersion : requestedRange
            } else if let latest = metadata.distTags["latest"], metadata.versions[latest] != nil {
                chosenVersion = latest
                targetDeps[pkgName] = useExact ? chosenVersion : "^\(chosenVersion)"
            } else if let best = Self.selectBestVersion(in: metadata, spec: "*") {
                chosenVersion = best.version
                targetDeps[pkgName] = useExact ? chosenVersion : "^\(chosenVersion)"
            } else {
                throw NpmInstallerError.versionNotFound(package: pkgName, spec: "latest")
            }
            fallbackVersions[pkgName] = chosenVersion
        }

        jsonDict[depKey] = targetDeps
        try Self.writeJSONObject(jsonDict, to: targetManifestURL)
        var details = try await installWithDetails(projectDir: projectDir, options: options, onProgress: onProgress)
        let installedByName = Dictionary(details.directDependencies, uniquingKeysWith: { first, _ in first })
        details.addedPackages = requestedNames.map { name in
            (name: name, version: installedByName[name] ?? fallbackVersions[name] ?? "0.0.0-shim")
        }
        return details
    }

    /// Removes one or more packages from `package.json`, prunes `node_modules`, and updates `bun.lock`.
    public func remove(
        packages: [String],
        projectDir: String,
        options: NpmInstallOptions = NpmInstallOptions(),
        onProgress: (@Sendable (NpmInstallProgress) -> Void)? = nil
    ) async throws -> InstallSummary {
        try await removeWithDetails(
            packages: packages,
            projectDir: projectDir,
            options: options,
            onProgress: onProgress
        ).summary
    }

    func removeWithDetails(
        packages: [String],
        projectDir: String,
        options: NpmInstallOptions = NpmInstallOptions(),
        onProgress: (@Sendable (NpmInstallProgress) -> Void)? = nil
    ) async throws -> InstallDetails {
        let rootURL = URL(fileURLWithPath: projectDir, isDirectory: true).standardizedFileURL
        let targetManifestURL = try Self.resolveTargetManifestURL(rootURL: rootURL, options: options)
        guard FileManager.default.fileExists(atPath: targetManifestURL.path) else {
            throw NpmInstallerError.packageJSONNotFound(targetManifestURL.path)
        }

        let fm = FileManager.default
        let previousInstallPaths = Self.existingInstalledRelativePaths(
            rootURL: rootURL,
            packageManager: options.packageManager
        )

        var jsonDict = try Self.loadRawJSONObject(at: targetManifestURL)
        let removalSet = Set(packages)
        var removedDirect = Set<String>()
        for section in ["dependencies", "devDependencies", "optionalDependencies", "peerDependencies"] {
            if var dict = jsonDict[section] as? [String: String] {
                for pkg in removalSet {
                    if dict.removeValue(forKey: pkg) != nil {
                        removedDirect.insert(pkg)
                    }
                }
                jsonDict[section] = dict
            }
        }

        try Self.writeJSONObject(jsonDict, to: targetManifestURL)

        let targetDirURL = targetManifestURL.deletingLastPathComponent()
        let nodeModulesURL = targetDirURL.appendingPathComponent("node_modules", isDirectory: true)
        for pkg in removalSet where Self.isSafePackageName(pkg) {
            let pkgURL = Self.packageInstallURL(nodeModulesURL: nodeModulesURL, packageName: pkg)
            var st = stat()
            if lstat(pkgURL.path, &st) == 0 || fm.fileExists(atPath: pkgURL.path) {
                try? fm.removeItem(at: pkgURL)
            }
            Self.removeEmptyScopeDirectoryIfNeeded(forPackageURL: pkgURL, nodeModulesURL: nodeModulesURL)
        }

        var details = try await installWithDetails(projectDir: projectDir, options: options, onProgress: onProgress)

        let newInstallPaths = Self.existingInstalledRelativePaths(
            rootURL: rootURL,
            packageManager: options.packageManager
        )
        let prunedPaths = previousInstallPaths.subtracting(newInstallPaths)
        for oldInstallPath in prunedPaths {
            Self.removeNodeModulesEntryIfSafe(relativePath: oldInstallPath, insideRoot: rootURL)
        }

        details.removedPackages = removedDirect.sorted()
        details.totalRemovedCount = max(details.removedPackages.count, prunedPaths.count)
        return details
    }

    /// Executes `install`, `add`, or `remove` from CLI arguments.
    public func executeCLI(
        subcommand: String,
        args: [String],
        cwd: String,
        env: [String: String],
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) async -> JSExecutionResult {
        var targetCwd = cwd
        var frozen = false
        var production = false
        var dev = false
        var exact = false
        var positionals: [String] = []

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--frozen-lockfile":
                frozen = true
            case "--production", "--prod":
                production = true
            case "-d", "-D", "--dev":
                dev = true
            case "-E", "--exact":
                exact = true
            case "--cwd":
                if i + 1 < args.count {
                    targetCwd = Self.resolveDirectory(args[i + 1], relativeTo: cwd)
                    i += 1
                }
            default:
                if arg.hasPrefix("--cwd=") {
                    let val = String(arg.dropFirst("--cwd=".count))
                    targetCwd = Self.resolveDirectory(val, relativeTo: cwd)
                } else if !arg.hasPrefix("-") {
                    positionals.append(arg)
                }
            }
            i += 1
        }

        let displayCmd: String
        switch subcommand {
        case "install", "i":
            displayCmd = "install"
        case "add":
            guard !positionals.isEmpty else {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: bun add [-d] [-E] <pkg...>\n")
            }
            displayCmd = "add"
        case "remove", "rm":
            guard !positionals.isEmpty else {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: bun remove <pkg...>\n")
            }
            displayCmd = "remove"
        default:
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "unsupported package command '\(subcommand)'\n")
        }

        let options = NpmInstallOptions(frozenLockfile: frozen, production: production, env: env)
        let isInteractive = (onStreamOutput != nil)
        let printer = onStreamOutput.map { BunProgressPrinter(sink: $0) }
        printer?.emitHeader(command: displayCmd)
        let startTime = CFAbsoluteTimeGetCurrent()

        let progressCallback: (@Sendable (NpmInstallProgress) -> Void)?
        if let printer {
            progressCallback = { @Sendable event in
                printer.emitProgress(event)
            }
        } else {
            progressCallback = nil
        }

        do {
            defer {
                printer?.clearProgressLine()
            }

            let details: InstallDetails
            switch displayCmd {
            case "install":
                let dir = positionals.first.map { Self.resolveDirectory($0, relativeTo: targetCwd) } ?? targetCwd
                details = try await installWithDetails(
                    projectDir: dir,
                    options: options,
                    onProgress: progressCallback
                )
            case "add":
                details = try await addWithDetails(
                    packages: positionals,
                    projectDir: targetCwd,
                    dev: dev,
                    exact: exact,
                    options: options,
                    onProgress: progressCallback
                )
            case "remove":
                details = try await removeWithDetails(
                    packages: positionals,
                    projectDir: targetCwd,
                    options: options,
                    onProgress: progressCallback
                )
            default:
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "unsupported package command '\(subcommand)'\n")
            }

            let elapsedText = Self.formatElapsed(CFAbsoluteTimeGetCurrent() - startTime)
            let out = Self.formatCLIOutput(
                displayCommand: displayCmd,
                details: details,
                elapsedText: elapsedText,
                isInteractive: isInteractive
            )
            return JSExecutionResult(exitCode: 0, stdout: out, stderr: "")
        } catch {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: \(error.localizedDescription)\n")
        }
    }

    static func formatElapsed(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        let ms = clamped * 1000.0
        if ms < 1000.0 {
            return String(format: "%.2fms", ms)
        }
        return String(format: "%.2fs", clamped)
    }

    private static func formatCLIOutput(
        displayCommand: String,
        details: InstallDetails,
        elapsedText: String,
        isInteractive: Bool
    ) -> String {
        var out = ""
        if !isInteractive {
            out += "bun \(displayCommand) v1.5.0 (vibearbor)\n"
        }

        switch displayCommand {
        case "install":
            let directCount = details.directDependencies.count
            let totalCount = details.summary.installedCount + 1
            if !details.didWriteLockfile && details.newlyMaterializedCount == 0 && details.summary.installedCount > 0 {
                if isInteractive {
                    out += "\nChecked \u{1B}[32m\(directCount) install\(directCount == 1 ? "" : "s")\u{1B}[0m across \(totalCount) package\(totalCount == 1 ? "" : "s") \u{1B}[2m(no changes)\u{1B}[0m \u{1B}[2m[\u{1B}[1m\(elapsedText)\u{1B}[0m\u{1B}[2m]\u{1B}[0m\n"
                } else {
                    out += "\nChecked \(directCount) install\(directCount == 1 ? "" : "s") across \(totalCount) package\(totalCount == 1 ? "" : "s") (no changes) [\(elapsedText)]\n"
                }
            } else {
                for (name, version) in details.directDependencies {
                    if isInteractive {
                        out += "\u{1B}[32m+\u{1B}[0m \u{1B}[1m\(name)\u{1B}[0m\u{1B}[2m@\(version)\u{1B}[0m\n"
                    } else {
                        out += "+ \(name)@\(version)\n"
                    }
                }
                let count = details.summary.installedCount
                if isInteractive {
                    out += "\n\u{1B}[32m\(count)\u{1B}[0m package\(count == 1 ? "" : "s") installed \u{1B}[2m[\u{1B}[1m\(elapsedText)\u{1B}[0m\u{1B}[2m]\u{1B}[0m\n"
                } else {
                    out += "\n\(count) package\(count == 1 ? "" : "s") installed [\(elapsedText)]\n"
                }
            }

        case "add":
            for (name, version) in details.addedPackages {
                if isInteractive {
                    out += "\u{1B}[32minstalled\u{1B}[0m \u{1B}[1m\(name)\u{1B}[0m\u{1B}[2m@\(version)\u{1B}[0m\n"
                } else {
                    out += "installed \(name)@\(version)\n"
                }
            }
            let addedCount = max(details.addedPackages.count, details.newlyMaterializedCount)
            if isInteractive {
                out += "\n\u{1B}[32m\(addedCount)\u{1B}[0m package\(addedCount == 1 ? "" : "s") installed \u{1B}[2m[\u{1B}[1m\(elapsedText)\u{1B}[0m\u{1B}[2m]\u{1B}[0m\n"
            } else {
                out += "\n\(addedCount) package\(addedCount == 1 ? "" : "s") installed [\(elapsedText)]\n"
            }

        case "remove":
            for name in details.removedPackages {
                if isInteractive {
                    out += "\u{1B}[31m-\u{1B}[0m \(name)\n"
                } else {
                    out += "- \(name)\n"
                }
            }
            let removedCount = max(details.removedPackages.count, details.totalRemovedCount)
            if isInteractive {
                out += "\n\u{1B}[1m\(removedCount)\u{1B}[0m package\(removedCount == 1 ? "" : "s") removed \u{1B}[2m[\u{1B}[1m\(elapsedText)\u{1B}[0m\u{1B}[2m]\u{1B}[0m\n"
            } else {
                out += "\n\(removedCount) package\(removedCount == 1 ? "" : "s") removed [\(elapsedText)]\n"
            }

        default:
            break
        }

        if !details.summary.shimmedPackages.isEmpty {
            let list = details.summary.shimmedPackages.joined(separator: ", ")
            if isInteractive {
                out += "\u{1B}[2m  note: shimmed for iPadOS -> \(list)\u{1B}[0m\n"
            } else {
                out += "  note: shimmed for iPadOS -> \(list)\n"
            }
        }
        if !details.summary.skippedOptionalPackages.isEmpty {
            let list = details.summary.skippedOptionalPackages.joined(separator: ", ")
            if isInteractive {
                out += "\u{1B}[2m  note: skipped incompatible optional package(s) -> \(list)\u{1B}[0m\n"
            } else {
                out += "  note: skipped incompatible optional package(s) -> \(list)\n"
            }
        }
        if details.summary.skippedLifecycleScriptCount > 0 {
            let count = details.summary.skippedLifecycleScriptCount
            if isInteractive {
                out += "\u{1B}[2m  note: skipped \(count) lifecycle script(s)\u{1B}[0m\n"
            } else {
                out += "  note: skipped \(count) lifecycle script(s)\n"
            }
        }
        for warning in details.summary.warnings {
            if warning.hasPrefix("Skipped "), warning.contains("lifecycle script(s)") {
                continue
            }
            if isInteractive {
                out += "\u{1B}[33mwarn\u{1B}[0m: \(warning)\n"
            } else {
                out += "warn: \(warning)\n"
            }
        }
        return out
    }

    // MARK: - Package Name & URL Validation

    static func isSafePackageName(_ name: String) -> Bool {
        if name == "bun:sqlite" {
            return true
        }
        guard !name.isEmpty, name.count <= 214 else { return false }
        if name.contains("\0") || name.contains("\\") || name.contains("..") {
            return false
        }
        if name.hasPrefix("/") || name.hasSuffix("/") || name.hasPrefix(".") {
            return false
        }
        if name.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return false
        }
        let segments = name.split(separator: "/", omittingEmptySubsequences: false)
        if segments.count == 1 {
            let pkg = String(segments[0])
            return !pkg.isEmpty && !pkg.hasPrefix(".") && !pkg.hasPrefix("_")
                && pkg.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == "." }
        }
        if segments.count == 2 {
            let scope = String(segments[0])
            let pkg = String(segments[1])
            guard scope.hasPrefix("@"), scope.count > 1, !pkg.isEmpty, !pkg.hasPrefix(".") else {
                return false
            }
            let scopeBody = String(scope.dropFirst())
            let validChars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
            return scopeBody.unicodeScalars.allSatisfy { validChars.contains($0) }
                && pkg.unicodeScalars.allSatisfy { validChars.contains($0) }
        }
        return false
    }

    static func validatePublicHTTPSURL(_ raw: String, isTarball: Bool) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              let rawHost = url.host?.lowercased(),
              !rawHost.isEmpty
        else {
            throw isTarball ? NpmInstallerError.unsafeTarballURL(raw) : NpmInstallerError.insecureRegistryURL(raw)
        }

        // Trim trailing FQDN dots (e.g. `localhost.` or `host.local.`) before host checks.
        var host = rawHost
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else {
            throw isTarball ? NpmInstallerError.unsafeTarballURL(raw) : NpmInstallerError.insecureRegistryURL(raw)
        }

        if host == "localhost"
            || host.hasSuffix(".localhost")
            || host.hasSuffix(".local")
            || host == "local"
            || isDisallowedIPHost(host)
        {
            throw isTarball ? NpmInstallerError.unsafeTarballURL(raw) : NpmInstallerError.insecureRegistryURL(raw)
        }

        return url
    }

    private static func isDisallowedIPHost(_ host: String) -> Bool {
        let bareHost: String
        if host.hasPrefix("[") && host.hasSuffix("]") {
            bareHost = String(host.dropFirst().dropLast())
        } else {
            bareHost = host
        }

        var v4 = in_addr()
        if inet_pton(AF_INET, bareHost, &v4) == 1 {
            let ip = UInt32(bigEndian: v4.s_addr)
            return isPrivateOrReservedIPv4(ip)
        }

        var v6 = in6_addr()
        if inet_pton(AF_INET6, bareHost, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            // :: (unspecified) or ::1 (loopback)
            if bytes[0..<15].allSatisfy({ $0 == 0 }) && (bytes[15] == 0 || bytes[15] == 1) {
                return true
            }
            // fc00::/7 (unique local)
            if (bytes[0] & 0xFE) == 0xFC {
                return true
            }
            // fe80::/10 (link-local)
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
                return true
            }
            // IPv4-mapped ::ffff:a.b.c.d
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                let mappedIP = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
                return isPrivateOrReservedIPv4(mappedIP)
            }
        }

        return false
    }

    private static func isPrivateOrReservedIPv4(_ ip: UInt32) -> Bool {
        let a = (ip >> 24) & 0xFF
        let b = (ip >> 16) & 0xFF
        if a == 0 { return true }                       // 0.0.0.0/8
        if a == 10 { return true }                      // 10.0.0.0/8
        if a == 127 { return true }                     // 127.0.0.0/8
        if a == 169 && b == 254 { return true }         // 169.254.0.0/16
        if a == 172 && (16...31).contains(b) { return true } // 172.16.0.0/12
        if a == 192 && b == 168 { return true }         // 192.168.0.0/16
        if a == 100 && (64...127).contains(b) { return true } // 100.64.0.0/10 CGNAT
        if a >= 224 { return true }                     // Multicast / reserved
        return false
    }

    // MARK: - JSONC & Lockfile Parsing

    /// Strips `//` line comments, `/* */` block comments, and trailing commas outside JSON string literals.
    public static func stripJSONC(_ raw: String) -> String {
        let chars = Array(raw)
        let n = chars.count
        var noComments: [Character] = []
        noComments.reserveCapacity(n)

        var i = 0
        var inString = false
        while i < n {
            let c = chars[i]
            if inString {
                noComments.append(c)
                if c == "\\" && i + 1 < n {
                    i += 1
                    noComments.append(chars[i])
                } else if c == "\"" {
                    inString = false
                }
                i += 1
                continue
            }

            if c == "\"" {
                inString = true
                noComments.append(c)
                i += 1
                continue
            }

            if c == "/" && i + 1 < n && chars[i + 1] == "/" {
                i += 2
                while i < n && chars[i] != "\n" && chars[i] != "\r" {
                    i += 1
                }
                continue
            }

            if c == "/" && i + 1 < n && chars[i + 1] == "*" {
                i += 2
                while i + 1 < n && !(chars[i] == "*" && chars[i + 1] == "/") {
                    i += 1
                }
                i = min(n, i + 2)
                continue
            }

            noComments.append(c)
            i += 1
        }

        // Remove trailing commas before `}` or `]` outside strings.
        var result: [Character] = []
        result.reserveCapacity(noComments.count)
        let m = noComments.count
        var j = 0
        inString = false
        while j < m {
            let c = noComments[j]
            if inString {
                result.append(c)
                if c == "\\" && j + 1 < m {
                    j += 1
                    result.append(noComments[j])
                } else if c == "\"" {
                    inString = false
                }
                j += 1
                continue
            }

            if c == "\"" {
                inString = true
                result.append(c)
                j += 1
                continue
            }

            if c == "," {
                var k = j + 1
                while k < m && noComments[k].isWhitespace {
                    k += 1
                }
                if k < m && (noComments[k] == "}" || noComments[k] == "]") {
                    j += 1
                    continue
                }
            }

            result.append(c)
            j += 1
        }

        return String(result)
    }

    static func parseBunLockPins(data: Data) -> [String: [SemverVersion]] {
        BunLockfileCodec.parseIfValid(data: data)?.pinsByPackage ?? [:]
    }

    static func splitPackageAtVersion(_ spec: String) -> (String, SemverVersion)? {
        let searchStart = spec.hasPrefix("@") ? (spec.firstIndex(of: "/") ?? spec.startIndex) : spec.startIndex
        guard let atIdx = spec[searchStart...].lastIndex(of: "@") else {
            return nil
        }
        let name = String(spec[..<atIdx])
        let verStr = String(spec[spec.index(after: atIdx)...])
        guard !name.isEmpty, let version = SemverVersion.parse(verStr) else {
            return nil
        }
        return (name, version)
    }

    // MARK: - Shared Internal Helpers

    static func resolveDirectory(_ path: String, relativeTo cwd: String) -> String {
        if (path as NSString).isAbsolutePath {
            return URL(fileURLWithPath: path).standardizedFileURL.path
        }
        return URL(fileURLWithPath: cwd).appendingPathComponent(path).standardizedFileURL.path
    }

    struct StoreRoots: Sendable {
        let metadataCacheRoot: String
        let packageStoreRoot: String
    }

    static func resolveStoreRoots(defaultRoot: String, options: NpmInstallOptions) -> StoreRoots {
        let env = options.env
        let isDefaultFallbackCache = defaultRoot.contains("vibearbor-npm-cache")

        let metaRoot: String
        if let explicitShared = options.sharedStoreRoot, !explicitShared.isEmpty {
            metaRoot = explicitShared
        } else if let npmCache = env["VIBEARBOR_NPM_CACHE_DIR"], !npmCache.isEmpty {
            metaRoot = npmCache
        } else if options.packageManager == .pnpm, let pnpmStore = env["VIBEARBOR_PNPM_STORE_DIR"], !pnpmStore.isEmpty {
            metaRoot = pnpmStore
        } else if let sharedEnv = env["VIBEARBOR_SHARED_PKG_STORE_DIR"], !sharedEnv.isEmpty {
            metaRoot = sharedEnv
        } else if isDefaultFallbackCache, let sandbox = env["VIBEARBOR_SANDBOX_ROOT"], !sandbox.isEmpty {
            metaRoot = (sandbox as NSString).appendingPathComponent("VibeArborInternal.noindex/bun/install/cache")
        } else {
            metaRoot = defaultRoot
        }

        let pkgStoreRoot: String
        if let explicitShared = options.sharedStoreRoot, !explicitShared.isEmpty {
            pkgStoreRoot = explicitShared
        } else if let sharedEnv = env["VIBEARBOR_SHARED_PKG_STORE_DIR"], !sharedEnv.isEmpty {
            pkgStoreRoot = sharedEnv
        } else if options.packageManager == .pnpm, let pnpmStore = env["VIBEARBOR_PNPM_STORE_DIR"], !pnpmStore.isEmpty {
            pkgStoreRoot = pnpmStore
        } else if let npmCache = env["VIBEARBOR_NPM_CACHE_DIR"], !npmCache.isEmpty {
            pkgStoreRoot = npmCache
        } else if isDefaultFallbackCache, let sandbox = env["VIBEARBOR_SANDBOX_ROOT"], !sandbox.isEmpty {
            pkgStoreRoot = (sandbox as NSString).appendingPathComponent("VibeArborInternal.noindex/pkg-store/sha512")
        } else {
            pkgStoreRoot = defaultRoot
        }

        return StoreRoots(metadataCacheRoot: metaRoot, packageStoreRoot: pkgStoreRoot)
    }

    static func sha512StoreBasePath(_ storeRoot: String) -> String {
        let trimmed = storeRoot.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.hasSuffix("/sha512") || trimmed == "sha512" {
            return storeRoot
        }
        return (storeRoot as NSString).appendingPathComponent("sha512")
    }

    static func sharedPackageStorePath(
        storeRoot: String,
        sha512Hex: String,
        packageName: String,
        version: String
    ) -> String {
        let base = sha512StoreBasePath(storeRoot)
        let bucket = String(sha512Hex.prefix(2))
        let prefix = String(sha512Hex.prefix(16))
        let safeName = packageName.replacingOccurrences(of: "/", with: "__")
        let safeVersion = version.replacingOccurrences(of: "/", with: "_")
        return ((base as NSString)
            .appendingPathComponent(bucket) as NSString)
            .appendingPathComponent("\(prefix)-\(safeName)@\(safeVersion)")
    }

    static func resolveCacheRoot(defaultRoot: String, projectRoot: String, env: [String: String]) -> String {
        resolveStoreRoots(defaultRoot: defaultRoot, options: NpmInstallOptions(env: env)).metadataCacheRoot
    }

    private static func loadExistingLockfile(
        projectDir: String,
        frozenLockfile: Bool,
        warnings: inout [String]
    ) throws -> (document: BunLockfileDocument?, pins: LockPins) {
        let fm = FileManager.default
        let bunLockPath = (projectDir as NSString).appendingPathComponent("bun.lock")
        let bunLockbPath = (projectDir as NSString).appendingPathComponent("bun.lockb")

        var existingDocument: BunLockfileDocument?
        var pinsByPkg: [String: [SemverVersion]] = [:]

        if fm.fileExists(atPath: bunLockPath) {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: bunLockPath))
                let parsed = try BunLockfileCodec.parse(data: data)
                existingDocument = parsed
                pinsByPkg = parsed.pinsByPackage
            } catch {
                if frozenLockfile {
                    throw NpmInstallerError.frozenLockfileViolation(
                        "Existing bun.lock could not be parsed under --frozen-lockfile."
                    )
                }
                warnings.append(
                    "Existing bun.lock could not be parsed; regenerating bun.lock from package.json."
                )
            }
        } else if fm.fileExists(atPath: bunLockbPath) {
            if frozenLockfile {
                throw NpmInstallerError.frozenLockfileViolation(
                    "Binary bun.lockb is not supported under --frozen-lockfile; run `bun install` with Bun 1.2+ to migrate to text bun.lock."
                )
            }
            warnings.append(
                "Binary bun.lockb detected; Bun binary lockfiles are not parsed directly. Resolving from package.json and writing bun.lock."
            )
        }

        if frozenLockfile && existingDocument == nil {
            throw NpmInstallerError.frozenLockfileViolation(
                "No bun.lock found while --frozen-lockfile was requested."
            )
        }

        return (existingDocument, LockPins(hasLockfile: existingDocument != nil, versionsByPackage: pinsByPkg))
    }

    static func removeNodeModulesEntryIfSafe(relativePath: String, insideRoot rootURL: URL) {
        guard relativePath.contains("node_modules/") else { return }
        let fm = FileManager.default
        let staleURL = rootURL.appendingPathComponent(relativePath, isDirectory: true)
        let resolvedStale = staleURL.standardizedFileURL.path
        let resolvedRoot = rootURL.standardizedFileURL.path
        guard resolvedStale.hasPrefix(resolvedRoot + "/"),
              staleURL.lastPathComponent != "node_modules"
        else {
            return
        }

        // Reject if any intermediate directory between rootURL and staleURL's parent is a symlink.
        let relParts = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var probe = rootURL
        for part in relParts.dropLast() {
            probe = probe.appendingPathComponent(part, isDirectory: true)
            var st = stat()
            if lstat(probe.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
                return
            }
        }

        var targetStat = stat()
        if lstat(resolvedStale, &targetStat) == 0 || fm.fileExists(atPath: resolvedStale) {
            try? fm.removeItem(atPath: resolvedStale)
        }

        let parentURL = staleURL.deletingLastPathComponent()
        let nodeModulesURL = parentURL.deletingLastPathComponent()
        if nodeModulesURL.lastPathComponent == "node_modules" {
            removeEmptyScopeDirectoryIfNeeded(forPackageURL: staleURL, nodeModulesURL: nodeModulesURL)
        }
    }

    static func removeEmptyScopeDirectoryIfNeeded(forPackageURL pkgURL: URL, nodeModulesURL: URL) {
        let scopeDir = pkgURL.deletingLastPathComponent()
        guard scopeDir.lastPathComponent.hasPrefix("@"),
              scopeDir.deletingLastPathComponent().standardizedFileURL.path == nodeModulesURL.standardizedFileURL.path
        else {
            return
        }
        let fm = FileManager.default
        if let contents = try? fm.contentsOfDirectory(atPath: scopeDir.path), contents.isEmpty {
            try? fm.removeItem(atPath: scopeDir.path)
        }
    }

    static func loadPackageManifest(at url: URL) throws -> PackageManifest {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw NpmInstallerError.packageJSONNotFound(url.path)
        }
        do {
            return try JSONDecoder().decode(PackageManifest.self, from: data)
        } catch {
            throw NpmInstallerError.invalidPackageJSON("\(url.path): \(error.localizedDescription)")
        }
    }

    static func loadRawJSONObject(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NpmInstallerError.invalidPackageJSON("Root JSON value must be an object in \(url.path).")
        }
        return dict
    }

    static func writeJSONObject(_ dict: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
        var finalData = data
        if finalData.last != 0x0A {
            finalData.append(0x0A)
        }
        try finalData.write(to: url, options: .atomic)
    }

    static func loadNpmrcConfig(projectDir: String, env: [String: String]) throws -> NpmrcConfig {
        var paths: [String] = []
        if let userConfig = env["NPM_CONFIG_USERCONFIG"], !userConfig.isEmpty {
            paths.append(userConfig)
        }
        let projectNpmrc = (projectDir as NSString).appendingPathComponent(".npmrc")
        paths.append(projectNpmrc)

        var config = NpmrcConfig(defaultRegistry: defaultRegistryURL, scopedRegistries: [:], authTokens: [:])
        for path in paths {
            guard FileManager.default.fileExists(atPath: path),
                  let text = try? String(contentsOfFile: path, encoding: .utf8)
            else {
                continue
            }
            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") {
                    continue
                }
                guard let eqIdx = trimmed.firstIndex(of: "=") else { continue }
                let key = String(trimmed[..<eqIdx]).trimmingCharacters(in: .whitespaces)
                var val = String(trimmed[trimmed.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
                if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
                    val = String(val.dropFirst().dropLast())
                }
                val = expandEnvVariables(val, env: env)

                if key == "registry" {
                    let validated = try validatePublicHTTPSURL(val, isTarball: false)
                    config.defaultRegistry = validated.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                } else if key.hasSuffix(":registry"), key.hasPrefix("@") {
                    let scope = String(key.dropLast(":registry".count))
                    let validated = try validatePublicHTTPSURL(val, isTarball: false)
                    config.scopedRegistries[scope] = validated.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                } else if key.hasSuffix(":_authToken") {
                    var prefix = String(key.dropLast(":_authToken".count))
                    if prefix.hasPrefix("//") {
                        prefix = String(prefix.dropFirst(2))
                    }
                    prefix = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    if !prefix.isEmpty && !val.isEmpty {
                        config.authTokens[prefix] = val
                    }
                }
            }
        }
        return config
    }

    private static func expandEnvVariables(_ input: String, env: [String: String]) -> String {
        guard input.contains("${") else { return input }
        var output = ""
        var i = input.startIndex
        while i < input.endIndex {
            if input[i...].hasPrefix("${"),
               let close = input[input.index(i, offsetBy: 2)...].firstIndex(of: "}")
            {
                let varName = String(input[input.index(i, offsetBy: 2)..<close])
                output += env[varName] ?? ""
                i = input.index(after: close)
            } else {
                output.append(input[i])
                i = input.index(after: i)
            }
        }
        return output
    }

    static func discoverWorkspaces(
        rootURL: URL,
        rootManifest: PackageManifest,
        warnings: inout [String]
    ) throws -> [WorkspaceManifest] {
        guard let patterns = rootManifest.workspaces?.patterns, !patterns.isEmpty else {
            return []
        }

        let fm = FileManager.default
        let resolvedRootPath = rootURL.resolvingSymlinksInPath().path
        var includedPaths: [String] = []
        var excludedPatterns: [String] = []

        for rawPattern in patterns {
            let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("!") {
                excludedPatterns.append(String(trimmed.dropFirst()).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
                continue
            }
            if trimmed.contains("..") {
                warnings.append("Ignored unsafe workspace pattern '\(trimmed)'.")
                continue
            }

            let cleaned = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if cleaned.hasSuffix("/*") || cleaned.hasSuffix("/**") {
                let baseRel = cleaned.hasSuffix("/**")
                    ? String(cleaned.dropLast(3))
                    : String(cleaned.dropLast(2))
                let baseURL = baseRel.isEmpty
                    ? rootURL
                    : rootURL.appendingPathComponent(baseRel, isDirectory: true)
                let resolvedBase = baseURL.resolvingSymlinksInPath().path
                guard resolvedBase == resolvedRootPath || resolvedBase.hasPrefix(resolvedRootPath + "/") else {
                    warnings.append("Ignored workspace path escaping root: '\(trimmed)'.")
                    continue
                }
                if let children = try? fm.contentsOfDirectory(at: baseURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                    for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                        let resolvedChild = child.resolvingSymlinksInPath().path
                        guard resolvedChild.hasPrefix(resolvedRootPath + "/") else { continue }
                        let pkgJSON = child.appendingPathComponent("package.json")
                        if fm.fileExists(atPath: pkgJSON.path) {
                            let rel = String(resolvedChild.dropFirst(resolvedRootPath.count + 1))
                            includedPaths.append(rel)
                        }
                    }
                }
            } else {
                let wsURL = rootURL.appendingPathComponent(cleaned, isDirectory: true)
                let resolvedWS = wsURL.resolvingSymlinksInPath().path
                guard resolvedWS.hasPrefix(resolvedRootPath + "/") else {
                    warnings.append("Ignored workspace path escaping root: '\(trimmed)'.")
                    continue
                }
                if fm.fileExists(atPath: wsURL.appendingPathComponent("package.json").path) {
                    let rel = String(resolvedWS.dropFirst(resolvedRootPath.count + 1))
                    includedPaths.append(rel)
                }
            }
        }

        var seen = Set<String>()
        var workspaces: [WorkspaceManifest] = []
        for rel in includedPaths {
            if seen.contains(rel) { continue }
            if excludedPatterns.contains(where: { rel == $0 || rel.hasPrefix($0 + "/") }) {
                continue
            }
            seen.insert(rel)
            let wsURL = rootURL.appendingPathComponent(rel, isDirectory: true)
            let manifest = try loadPackageManifest(at: wsURL.appendingPathComponent("package.json"))
            workspaces.append(WorkspaceManifest(relativePath: rel, url: wsURL, manifest: manifest))
        }
        return workspaces
    }

    static func parseAddArgument(_ raw: String) throws -> (name: String, range: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NpmInstallerError.invalidPackageName(raw)
        }
        if trimmed.hasPrefix("@") {
            guard let slashIdx = trimmed.firstIndex(of: "/") else {
                throw NpmInstallerError.invalidPackageName(raw)
            }
            let afterSlash = trimmed.index(after: slashIdx)
            if let atIdx = trimmed[afterSlash...].firstIndex(of: "@") {
                let name = String(trimmed[..<atIdx])
                let range = String(trimmed[trimmed.index(after: atIdx)...])
                return (name, range.isEmpty ? nil : range)
            }
            return (trimmed, nil)
        }
        if let atIdx = trimmed.firstIndex(of: "@") {
            let name = String(trimmed[..<atIdx])
            let range = String(trimmed[trimmed.index(after: atIdx)...])
            return (name, range.isEmpty ? nil : range)
        }
        return (trimmed, nil)
    }

    static func isSafeVersionString(_ version: String) -> Bool {
        guard !version.isEmpty,
              !version.contains("\0"),
              !version.contains("/"),
              !version.contains("\\")
        else {
            return false
        }
        let parts = version.split(separator: "/", omittingEmptySubsequences: false)
        if parts.contains("..") || parts.contains(".") || version.contains("..") {
            return false
        }
        return true
    }

    static func isSafeBinName(_ name: String) -> Bool {
        guard !name.isEmpty,
              name != ".",
              name != "..",
              !name.contains("/"),
              !name.contains("\\"),
              !name.contains("\0")
        else {
            return false
        }
        return true
    }

    static func validatedBinEntries(
        rawEntries: [String: String],
        in pkgDir: URL
    ) -> [String: String] {
        guard !rawEntries.isEmpty else { return [:] }
        let pkgPolicy = SandboxPolicy(sandboxRoot: pkgDir.path)
        var out: [String: String] = [:]
        for (binName, relTarget) in rawEntries {
            guard isSafeBinName(binName),
                  !relTarget.isEmpty,
                  !relTarget.hasPrefix("/"),
                  !relTarget.contains("\0"),
                  !relTarget.contains("\\"),
                  case .success = pkgPolicy.resolvePath(relTarget, relativeTo: pkgDir.path)
            else {
                continue
            }
            out[binName] = relTarget
        }
        return out
    }

    static func selectBestVersion(in metadata: AbbreviatedPackageMetadata, spec: String, pinnedVersions: [SemverVersion] = []) -> AbbreviatedVersion? {
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        if let tagTarget = metadata.distTags[trimmed],
           isSafeVersionString(tagTarget),
           let ver = metadata.versions[tagTarget],
           isSafeVersionString(ver.version)
        {
            return ver
        }
        guard let range = SemverRange.parse(trimmed) else {
            return selectDistTagFromOrUnion(
                in: metadata,
                spec: trimmed,
                pinnedVersions: pinnedVersions
            )
        }

        // Fast-path: check pinned versions from bun.lock first.
        let matchingPins = pinnedVersions.filter { pin in
            range.satisfies(pin) && metadata.versions[pin.description] != nil
        }
        if let bestPin = matchingPins.max(),
           let exact = metadata.versions[bestPin.description],
           isSafeVersionString(exact.version)
        {
            return exact
        }

        if !pinnedVersions.isEmpty,
           trimmed.contains("||"),
           let distTagPin = selectDistTagFromOrUnion(
               in: metadata,
               spec: trimmed,
               pinnedVersions: pinnedVersions,
               pinnedOnly: true
           )
        {
            return distTagPin
        }

        let parsedPairs: [(parsed: SemverVersion, meta: AbbreviatedVersion)] = metadata.versions.compactMap { key, meta in
            guard isSafeVersionString(meta.version),
                  let v = SemverVersion.parse(key) ?? SemverVersion.parse(meta.version)
            else {
                return nil
            }
            return (v, meta)
        }
        guard let bestVersion = range.bestMatch(in: parsedPairs.map(\.parsed)) else {
            return selectDistTagFromOrUnion(
                in: metadata,
                spec: trimmed,
                pinnedVersions: pinnedVersions
            )
        }
        return parsedPairs.first(where: { $0.parsed == bestVersion })?.meta
    }

    private static func selectDistTagFromOrUnion(
        in metadata: AbbreviatedPackageMetadata,
        spec: String,
        pinnedVersions: [SemverVersion] = [],
        pinnedOnly: Bool = false
    ) -> AbbreviatedVersion? {
        guard spec.contains("||") else {
            return nil
        }
        let branches = SemverRange.splitByOr(spec)
        guard !branches.contains(where: \.isEmpty) else {
            return nil
        }

        var distTagBranches: [String] = []
        for branch in branches {
            if SemverRange.parseComparatorSet(branch) != nil {
                continue
            }
            guard SemverRange.isDistTagIdentifier(branch) else {
                // Reject malformed comparator branches such as `">= || latest"`.
                return nil
            }
            distTagBranches.append(branch)
        }

        let resolvedTargets: [(parsed: SemverVersion?, meta: AbbreviatedVersion)] = distTagBranches.compactMap { branch in
            guard let tagTarget = metadata.distTags[branch],
                  isSafeVersionString(tagTarget),
                  let ver = metadata.versions[tagTarget],
                  isSafeVersionString(ver.version)
            else {
                return nil
            }
            let parsed = SemverVersion.parse(tagTarget) ?? SemverVersion.parse(ver.version)
            return (parsed, ver)
        }

        if !pinnedVersions.isEmpty {
            let matchingPins = resolvedTargets.compactMap { entry -> (SemverVersion, AbbreviatedVersion)? in
                guard let parsed = entry.parsed, pinnedVersions.contains(parsed) else {
                    return nil
                }
                return (parsed, entry.meta)
            }
            if let bestPin = matchingPins.max(by: { $0.0 < $1.0 }) {
                return bestPin.1
            }
        }

        return pinnedOnly ? nil : resolvedTargets.first?.meta
    }

    static func packageInstallURL(nodeModulesURL: URL, packageName: String) -> URL {
        let parts = packageName.split(separator: "/").map(String.init)
        var url = nodeModulesURL
        for part in parts {
            url = url.appendingPathComponent(part, isDirectory: true)
        }
        return url
    }
}

// MARK: - Internal Models & Registry Client

struct NpmrcConfig: Sendable {
    var defaultRegistry: String
    var scopedRegistries: [String: String]
    var authTokens: [String: String]

    func registryURL(forPackage name: String) -> String {
        if name.hasPrefix("@"), let slashIdx = name.firstIndex(of: "/") {
            let scope = String(name[..<slashIdx])
            if let scoped = scopedRegistries[scope] {
                return scoped
            }
        }
        return defaultRegistry
    }

    func authToken(for url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        let portSuffix = url.port.map { ":\($0)" } ?? ""
        let hostAndPort = host + portSuffix
        let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        // Check most specific prefix first.
        for (key, token) in authTokens.sorted(by: { $0.key.count > $1.key.count }) {
            let lowerKey = key.lowercased()
            if lowerKey == hostAndPort || lowerKey == host {
                return token
            }
            if !path.isEmpty && "\(hostAndPort)/\(path)".hasPrefix(lowerKey) {
                return token
            }
        }
        return nil
    }
}

private struct LockPins: Sendable {
    let hasLockfile: Bool
    let versionsByPackage: [String: [SemverVersion]]
}

struct InstallDetails: Sendable {
    let summary: InstallSummary
    let didWriteLockfile: Bool
    let directDependencies: [(name: String, version: String)]
    let newlyMaterializedCount: Int
    var addedPackages: [(name: String, version: String)] = []
    var removedPackages: [String] = []
    var totalRemovedCount: Int = 0
}

private final class BunProgressPrinter: @unchecked Sendable {
    private let lock = NSLock()
    private let minInterval: TimeInterval
    private let sink: @Sendable (String) -> Void
    private var lastEmitTime: CFAbsoluteTime = 0
    private var lastPhase: NpmInstallProgress.Phase?

    init(minInterval: TimeInterval = 0.04, sink: @escaping @Sendable (String) -> Void) {
        self.minInterval = minInterval
        self.sink = sink
    }

    func emitHeader(command: String) {
        sink("\u{1B}[1mbun \(command) \u{1B}[0m\u{1B}[2mv1.5.0 (vibearbor)\u{1B}[0m\n")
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

            switch event.phase {
            case .resolving:
                let label = event.packageName ?? "Resolving"
                return "\r\u{1B}[2K  🔍 \(label) [\(event.completed)/\(event.total)]"
            case .downloading:
                let label = event.packageName ?? "Downloading"
                return "\r\u{1B}[2K  🚚 \(label) [\(event.completed)/\(event.total)]"
            case .linking:
                return "\r\u{1B}[2K  📦 Linking [\(event.completed)/\(event.total)]"
            case .savingLockfile:
                return "\r\u{1B}[2K  🔒 Saving lockfile..."
            }
        }
        if let line {
            sink(line)
        }
    }

    func clearProgressLine() {
        sink("\r\u{1B}[2K")
    }
}

struct WorkspaceManifest: Sendable {
    let relativePath: String
    let url: URL
    let manifest: PackageManifest
}

private struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int?

    init(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

private enum ResilientJSONDecode {
    static func decodeStringMap<K: CodingKey>(
        from container: KeyedDecodingContainer<K>,
        forKey key: K
    ) -> [String: String]? {
        if let direct = try? container.decodeIfPresent([String: String].self, forKey: key) {
            return direct
        }
        guard let nested = try? container.nestedContainer(keyedBy: DynamicCodingKey.self, forKey: key) else {
            return nil
        }
        var out: [String: String] = [:]
        for k in nested.allKeys {
            if let str = try? nested.decode(String.self, forKey: k) {
                out[k.stringValue] = str
            }
        }
        return out
    }

    static func decodeStringArray<K: CodingKey>(
        from container: KeyedDecodingContainer<K>,
        forKey key: K
    ) -> [String]? {
        if let arr = try? container.decodeIfPresent([String].self, forKey: key) {
            return arr
        }
        if let single = try? container.decodeIfPresent(String.self, forKey: key) {
            return [single]
        }
        return nil
    }

    static func decodeEnginesMap<K: CodingKey>(
        from container: KeyedDecodingContainer<K>,
        forKey key: K
    ) -> [String: String]? {
        if let map = decodeStringMap(from: container, forKey: key) {
            return map
        }
        // Legacy packages (e.g. punycode 0.0.1337..1.2.4) store `"engines": ["node", "rhino"]`.
        // Tolerate array or unexpected forms by returning nil without failing version decoding.
        return nil
    }

    static func decodeLicenseString<K: CodingKey>(
        from container: KeyedDecodingContainer<K>,
        forKey key: K
    ) -> String? {
        if let str = try? container.decodeIfPresent(String.self, forKey: key) {
            return str
        }
        if let nested = try? container.nestedContainer(keyedBy: DynamicCodingKey.self, forKey: key),
           let typeStr = try? nested.decode(String.self, forKey: DynamicCodingKey(stringValue: "type"))
        {
            return typeStr
        }
        return nil
    }
}

struct PnpmManifestSection: Codable, Sendable {
    let onlyBuiltDependencies: [String]?
}

struct PackageManifest: Codable, Sendable {
    let name: String?
    let version: String?
    let dependencies: [String: String]?
    let devDependencies: [String: String]?
    let optionalDependencies: [String: String]?
    let peerDependencies: [String: String]?
    let workspaces: WorkspacesField?
    let scripts: [String: String]?
    let bin: BinField?
    let engines: [String: String]?
    let os: [String]?
    let cpu: [String]?
    let license: String?
    let pnpm: PnpmManifestSection?

    enum CodingKeys: String, CodingKey {
        case name, version, dependencies, devDependencies, optionalDependencies, peerDependencies
        case workspaces, scripts, bin, engines, os, cpu, license, pnpm
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try? c.decodeIfPresent(String.self, forKey: .name)
        self.version = try? c.decodeIfPresent(String.self, forKey: .version)
        self.dependencies = ResilientJSONDecode.decodeStringMap(from: c, forKey: .dependencies)
        self.devDependencies = ResilientJSONDecode.decodeStringMap(from: c, forKey: .devDependencies)
        self.optionalDependencies = ResilientJSONDecode.decodeStringMap(from: c, forKey: .optionalDependencies)
        self.peerDependencies = ResilientJSONDecode.decodeStringMap(from: c, forKey: .peerDependencies)
        self.workspaces = try? c.decodeIfPresent(WorkspacesField.self, forKey: .workspaces)
        self.scripts = ResilientJSONDecode.decodeStringMap(from: c, forKey: .scripts)
        self.bin = try? c.decodeIfPresent(BinField.self, forKey: .bin)
        self.engines = ResilientJSONDecode.decodeEnginesMap(from: c, forKey: .engines)
        self.os = ResilientJSONDecode.decodeStringArray(from: c, forKey: .os)
        self.cpu = ResilientJSONDecode.decodeStringArray(from: c, forKey: .cpu)
        self.license = ResilientJSONDecode.decodeLicenseString(from: c, forKey: .license)
        self.pnpm = try? c.decodeIfPresent(PnpmManifestSection.self, forKey: .pnpm)
    }
}

enum WorkspacesField: Codable, Sendable {
    case array([String])
    case object(WorkspacesObject)

    struct WorkspacesObject: Codable, Sendable {
        let packages: [String]?
    }

    var patterns: [String] {
        switch self {
        case let .array(arr):
            return arr
        case let .object(obj):
            return obj.packages ?? []
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let arr = try? container.decode([String].self) {
            self = .array(arr)
        } else {
            self = .object(try container.decode(WorkspacesObject.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .array(arr):
            try container.encode(arr)
        case let .object(obj):
            try container.encode(obj)
        }
    }
}

enum BinField: Codable, Sendable {
    case single(String)
    case map([String: String])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self = .single(str)
        } else if let dict = try? container.decode([String: String].self) {
            self = .map(dict)
        } else {
            self = .map([:])
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .single(str):
            try container.encode(str)
        case let .map(dict):
            try container.encode(dict)
        }
    }

    func resolvedEntries(packageName: String) -> [String: String] {
        switch self {
        case let .single(path):
            let binName = packageName.split(separator: "/").last.map(String.init) ?? packageName
            let normalized = Self.normalizeBinPath(path)
            guard NpmInstaller.isSafeBinName(binName), Self.isSafeRelativeBinTarget(normalized) else {
                return [:]
            }
            return [binName: normalized]
        case let .map(dict):
            var out: [String: String] = [:]
            for (k, v) in dict {
                let normalized = Self.normalizeBinPath(v)
                guard NpmInstaller.isSafeBinName(k), Self.isSafeRelativeBinTarget(normalized) else {
                    continue
                }
                out[k] = normalized
            }
            return out
        }
    }

    private static func isSafeRelativeBinTarget(_ path: String) -> Bool {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.contains("\0"),
              !path.contains("\\")
        else {
            return false
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        return !segments.contains("..")
    }

    private static func normalizeBinPath(_ raw: String) -> String {
        var p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while p.hasPrefix("./") {
            p = String(p.dropFirst(2))
        }
        return p
    }
}

struct AbbreviatedPackageMetadata: Codable, Sendable {
    let name: String?
    let distTags: [String: String]
    let versions: [String: AbbreviatedVersion]

    enum CodingKeys: String, CodingKey {
        case name
        case distTags = "dist-tags"
        case versions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try? c.decodeIfPresent(String.self, forKey: .name)
        self.distTags = ResilientJSONDecode.decodeStringMap(from: c, forKey: .distTags) ?? [:]

        var decodedVersions: [String: AbbreviatedVersion] = [:]
        if let versionsContainer = try? c.nestedContainer(keyedBy: DynamicCodingKey.self, forKey: .versions) {
            for key in versionsContainer.allKeys {
                if let versionObj = try? versionsContainer.decode(AbbreviatedVersion.self, forKey: key) {
                    decodedVersions[key.stringValue] = versionObj
                }
            }
        }
        self.versions = decodedVersions
    }
}

struct AbbreviatedVersion: Codable, Sendable {
    let name: String?
    let version: String
    let dependencies: [String: String]?
    let optionalDependencies: [String: String]?
    let peerDependencies: [String: String]?
    let peerDependenciesMeta: [String: PeerMeta]?
    let os: [String]?
    let cpu: [String]?
    let libc: [String]?
    let scripts: [String: String]?
    let bin: BinField?
    let dist: DistMetadata?
    let engines: [String: String]?
    let license: String?

    enum CodingKeys: String, CodingKey {
        case name, version, dependencies, optionalDependencies, peerDependencies
        case peerDependenciesMeta, os, cpu, libc, scripts, bin, dist, engines, license
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try c.decode(String.self, forKey: .version)
        self.name = try? c.decodeIfPresent(String.self, forKey: .name)
        self.dependencies = ResilientJSONDecode.decodeStringMap(from: c, forKey: .dependencies)
        self.optionalDependencies = ResilientJSONDecode.decodeStringMap(from: c, forKey: .optionalDependencies)
        self.peerDependencies = ResilientJSONDecode.decodeStringMap(from: c, forKey: .peerDependencies)
        if let metaContainer = try? c.nestedContainer(keyedBy: DynamicCodingKey.self, forKey: .peerDependenciesMeta) {
            var metaMap: [String: PeerMeta] = [:]
            for k in metaContainer.allKeys {
                if let entry = try? metaContainer.decode(PeerMeta.self, forKey: k) {
                    metaMap[k.stringValue] = entry
                }
            }
            self.peerDependenciesMeta = metaMap
        } else {
            self.peerDependenciesMeta = nil
        }
        self.os = ResilientJSONDecode.decodeStringArray(from: c, forKey: .os)
        self.cpu = ResilientJSONDecode.decodeStringArray(from: c, forKey: .cpu)
        self.libc = ResilientJSONDecode.decodeStringArray(from: c, forKey: .libc)
        self.scripts = ResilientJSONDecode.decodeStringMap(from: c, forKey: .scripts)
        self.bin = try? c.decodeIfPresent(BinField.self, forKey: .bin)
        self.dist = try? c.decodeIfPresent(DistMetadata.self, forKey: .dist)
        self.engines = ResilientJSONDecode.decodeEnginesMap(from: c, forKey: .engines)
        self.license = ResilientJSONDecode.decodeLicenseString(from: c, forKey: .license)
    }

    init(
        name: String? = nil,
        version: String,
        dependencies: [String: String]? = nil,
        optionalDependencies: [String: String]? = nil,
        peerDependencies: [String: String]? = nil,
        peerDependenciesMeta: [String: PeerMeta]? = nil,
        os: [String]? = nil,
        cpu: [String]? = nil,
        libc: [String]? = nil,
        scripts: [String: String]? = nil,
        bin: BinField? = nil,
        dist: DistMetadata? = nil,
        engines: [String: String]? = nil,
        license: String? = nil
    ) {
        self.name = name
        self.version = version
        self.dependencies = dependencies
        self.optionalDependencies = optionalDependencies
        self.peerDependencies = peerDependencies
        self.peerDependenciesMeta = peerDependenciesMeta
        self.os = os
        self.cpu = cpu
        self.libc = libc
        self.scripts = scripts
        self.bin = bin
        self.dist = dist
        self.engines = engines
        self.license = license
    }

    struct PeerMeta: Codable, Sendable {
        let optional: Bool?
    }

    struct DistMetadata: Codable, Sendable {
        let tarball: String?
        let integrity: String?
        let shasum: String?
    }
}

final class SafeRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let isTarball: Bool
    private let lock = NSLock()
    private var _rejectedError: Error?

    init(isTarball: Bool) {
        self.isTarball = isTarball
    }

    var rejectedError: Error? {
        lock.withLock { _rejectedError }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let newURL = request.url else {
            let err = isTarball
                ? NpmInstallerError.unsafeTarballURL("")
                : NpmInstallerError.insecureRegistryURL("")
            lock.withLock { _rejectedError = err }
            completionHandler(nil)
            return
        }

        do {
            _ = try NpmInstaller.validatePublicHTTPSURL(newURL.absoluteString, isTarball: isTarball)
        } catch {
            lock.withLock { _rejectedError = error }
            completionHandler(nil)
            return
        }

        var sanitizedRequest = request
        if !Self.isSameOrigin(task.originalRequest?.url, newURL)
            || !Self.isSameOrigin(task.currentRequest?.url, newURL)
        {
            sanitizedRequest.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(sanitizedRequest)
    }

    private static func isSameOrigin(_ lhs: URL?, _ rhs: URL) -> Bool {
        guard let lhs,
              let lhsScheme = lhs.scheme?.lowercased(),
              let rhsScheme = rhs.scheme?.lowercased(),
              lhsScheme == rhsScheme,
              let lhsHost = lhs.host?.lowercased(),
              let rhsHost = rhs.host?.lowercased(),
              lhsHost == rhsHost
        else {
            return false
        }
        return effectivePort(for: lhs, scheme: lhsScheme) == effectivePort(for: rhs, scheme: rhsScheme)
    }

    private static func effectivePort(for url: URL, scheme: String) -> Int? {
        if let port = url.port {
            return port
        }
        switch scheme {
        case "https":
            return 443
        case "http":
            return 80
        default:
            return nil
        }
    }
}

actor RegistryMetadataClient {
    private static let maxMemoryCacheEntries = 4

    private let cacheRoot: String
    private let npmrc: NpmrcConfig
    private let urlSession: URLSession
    private var memoryCache: [String: AbbreviatedPackageMetadata] = [:]
    private var cacheOrder: [String] = []

    init(cacheRoot: String, npmrc: NpmrcConfig, urlSession: URLSession) {
        self.cacheRoot = cacheRoot
        self.npmrc = npmrc
        self.urlSession = urlSession
    }

    func clearMemoryCache() {
        memoryCache.removeAll(keepingCapacity: false)
        cacheOrder.removeAll(keepingCapacity: false)
    }

    func fetchMetadata(for packageName: String) async throws -> AbbreviatedPackageMetadata {
        if let cached = memoryCache[packageName] {
            touchLRUKey(packageName)
            return cached
        }

        let baseRegistry = npmrc.registryURL(forPackage: packageName)
        let encodedPkg = Self.encodePackageName(packageName)
        let rawURL = "\(baseRegistry)/\(encodedPkg)"
        let url = try NpmInstaller.validatePublicHTTPSURL(rawURL, isTarball: false)

        let metaDir = (cacheRoot as NSString).appendingPathComponent("_meta")
        try? FileManager.default.createDirectory(atPath: metaDir, withIntermediateDirectories: true)
        let cacheKey = Self.sha256Hex(rawURL)
        let bodyFile = (metaDir as NSString).appendingPathComponent("\(cacheKey).json")
        let etagFile = (metaDir as NSString).appendingPathComponent("\(cacheKey).etag")

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/vnd.npm.install-v1+json", forHTTPHeaderField: "Accept")
        if let token = npmrc.authToken(for: url) {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let hasCachedBody = FileManager.default.fileExists(atPath: bodyFile)
        if hasCachedBody,
           let cachedEtag = try? String(contentsOfFile: etagFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !cachedEtag.isEmpty
        {
            request.setValue(cachedEtag, forHTTPHeaderField: "If-None-Match")
        }

        let redirectDelegate = SafeRedirectDelegate(isTarball: false)
        let (data, response) = try await urlSession.data(for: request, delegate: redirectDelegate)
        if let redirectError = redirectDelegate.rejectedError {
            throw redirectError
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw NpmInstallerError.registryHTTPError(package: packageName, statusCode: -1)
        }

        let payloadData: Data
        if httpResponse.statusCode == 304,
           hasCachedBody,
           let existingBody = FileManager.default.contents(atPath: bodyFile)
        {
            payloadData = existingBody
        } else if (200...299).contains(httpResponse.statusCode) {
            payloadData = data
            try? payloadData.write(to: URL(fileURLWithPath: bodyFile), options: .atomic)
            if let etag = httpResponse.value(forHTTPHeaderField: "ETag"), !etag.isEmpty {
                try? etag.write(toFile: etagFile, atomically: true, encoding: .utf8)
            }
        } else {
            throw NpmInstallerError.registryHTTPError(package: packageName, statusCode: httpResponse.statusCode)
        }

        let decoded = try autoreleasepool {
            try JSONDecoder().decode(AbbreviatedPackageMetadata.self, from: payloadData)
        }
        storeInMemoryCache(decoded, for: packageName)
        return decoded
    }

    private func touchLRUKey(_ packageName: String) {
        if let idx = cacheOrder.firstIndex(of: packageName) {
            cacheOrder.remove(at: idx)
        }
        cacheOrder.append(packageName)
    }

    private func storeInMemoryCache(_ metadata: AbbreviatedPackageMetadata, for packageName: String) {
        memoryCache[packageName] = metadata
        touchLRUKey(packageName)
        while cacheOrder.count > Self.maxMemoryCacheEntries {
            let evicted = cacheOrder.removeFirst()
            memoryCache.removeValue(forKey: evicted)
        }
    }

    private static func encodePackageName(_ name: String) -> String {
        if name.hasPrefix("@") {
            return name.replacingOccurrences(of: "/", with: "%2F")
        }
        return name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name
    }

    private static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Resolution & Materialization Session

struct ResolvedDownload: Sendable {
    let cacheKey: String
    let packageName: String
    let version: String
    let tarballURL: URL?
    let expectedIntegrity: String?
    let expectedShasum: String?
    let isOptional: Bool
    let isShimmed: Bool
    let shimTarget: String?
    let cacheDirectory: String?
    let reusedFromCache: Bool
    let skippedOptional: Bool
}

extension NpmInstaller {
    static func sha512HexFromSRI(_ sri: String) -> String? {
        let tokens = sri.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let token = tokens.first(where: { $0.hasPrefix("sha512-") }) else { return nil }
        let b64 = String(token.dropFirst("sha512-".count))
        guard let data = Data(base64Encoded: b64) else { return nil }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    static func hasMatchingInstalledPackageOnDisk(
        destURL: URL,
        expectedName: String,
        expectedVersion: String
    ) -> Bool {
        let pkgJSON = destURL.appendingPathComponent("package.json")
        return autoreleasepool {
            guard let data = try? Data(contentsOf: pkgJSON),
                  let manifest = try? JSONDecoder().decode(PackageManifest.self, from: data),
                  manifest.name == expectedName,
                  manifest.version == expectedVersion
            else {
                return false
            }
            return true
        }
    }

    static func hasMatchingShimOnDisk(
        installName: String,
        version: String,
        destURL: URL
    ) -> Bool {
        let pkgJSON = destURL.appendingPathComponent("package.json")
        return autoreleasepool {
            guard let data = try? Data(contentsOf: pkgJSON),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["vibearborShim"] as? Bool) == true,
                  (obj["name"] as? String) == installName,
                  (obj["version"] as? String) == version
            else {
                return false
            }
            return true
        }
    }

    static func countLifecycleScripts(in meta: AbbreviatedVersion, extractedDir: URL) -> Int {
        var scriptKeys = Set((meta.scripts ?? [:]).keys)
        if scriptKeys.isEmpty {
            let pkgJSON = extractedDir.appendingPathComponent("package.json")
            autoreleasepool {
                if let data = try? Data(contentsOf: pkgJSON),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let scripts = obj["scripts"] as? [String: Any]
                {
                    scriptKeys = Set(scripts.keys)
                }
            }
        }
        return scriptKeys.intersection(lifecycleScriptNames).count
    }

    static func matchingOnlyBuiltDependencies(
        in meta: AbbreviatedVersion,
        extractedDir: URL,
        packageName: String,
        allowList: Set<String>
    ) -> Bool {
        guard allowList.contains(packageName) else { return false }
        return countLifecycleScripts(in: meta, extractedDir: extractedDir) > 0
    }

    static func downloadAndExtractShared(
        packageName: String,
        version: String,
        tarballString: String?,
        expectedIntegrity: String?,
        expectedShasum: String?,
        isOptional: Bool,
        metadataCacheRoot: String,
        packageStoreRoot: String,
        npmrc: NpmrcConfig,
        urlSession: URLSession,
        archiveExtractor: any PackageArchiveExtracting
    ) async throws -> ResolvedDownload {
        let cacheKey = "\(packageName)@\(version)#\(expectedIntegrity ?? expectedShasum ?? "")"
        guard isSafePackageName(packageName), isSafeVersionString(version) else {
            throw NpmInstallerError.versionNotFound(package: packageName, spec: version)
        }

        guard let tarballStr = tarballString, !tarballStr.isEmpty else {
            if isOptional {
                return ResolvedDownload(
                    cacheKey: cacheKey,
                    packageName: packageName,
                    version: version,
                    tarballURL: nil,
                    expectedIntegrity: expectedIntegrity,
                    expectedShasum: expectedShasum,
                    isOptional: true,
                    isShimmed: false,
                    shimTarget: nil,
                    cacheDirectory: nil,
                    reusedFromCache: false,
                    skippedOptional: true
                )
            }
            throw NpmInstallerError.downloadFailed(url: packageName, reason: "Missing tarball URL in registry metadata.")
        }

        let tarballURL = try validatePublicHTTPSURL(tarballStr, isTarball: true)

        if let expectedIntegrity, let expectedHex = sha512HexFromSRI(expectedIntegrity) {
            let candidateStoreDir = sharedPackageStorePath(
                storeRoot: packageStoreRoot,
                sha512Hex: expectedHex,
                packageName: packageName,
                version: version
            )
            let marker = (candidateStoreDir as NSString).appendingPathComponent(".vibearbor-complete")
            if FileManager.default.fileExists(atPath: marker) {
                return ResolvedDownload(
                    cacheKey: cacheKey,
                    packageName: packageName,
                    version: version,
                    tarballURL: tarballURL,
                    expectedIntegrity: expectedIntegrity,
                    expectedShasum: expectedShasum,
                    isOptional: isOptional,
                    isShimmed: false,
                    shimTarget: nil,
                    cacheDirectory: candidateStoreDir,
                    reusedFromCache: true,
                    skippedOptional: false
                )
            }
        }

        var request = URLRequest(url: tarballURL)
        request.httpMethod = "GET"
        if let token = npmrc.authToken(for: tarballURL) {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let redirectDelegate = SafeRedirectDelegate(isTarball: true)
        let (downloadedFileURL, response): (URL, URLResponse)
        do {
            (downloadedFileURL, response) = try await urlSession.download(for: request, delegate: redirectDelegate)
        } catch {
            if let redirectError = redirectDelegate.rejectedError {
                throw redirectError
            }
            if isOptional {
                return ResolvedDownload(
                    cacheKey: cacheKey,
                    packageName: packageName,
                    version: version,
                    tarballURL: tarballURL,
                    expectedIntegrity: expectedIntegrity,
                    expectedShasum: expectedShasum,
                    isOptional: true,
                    isShimmed: false,
                    shimTarget: nil,
                    cacheDirectory: nil,
                    reusedFromCache: false,
                    skippedOptional: true
                )
            }
            throw NpmInstallerError.downloadFailed(url: tarballURL.absoluteString, reason: error.localizedDescription)
        }
        defer {
            try? FileManager.default.removeItem(at: downloadedFileURL)
        }

        if let redirectError = redirectDelegate.rejectedError {
            throw redirectError
        }

        if let httpResp = response as? HTTPURLResponse, !(200...299).contains(httpResp.statusCode) {
            if isOptional {
                return ResolvedDownload(
                    cacheKey: cacheKey,
                    packageName: packageName,
                    version: version,
                    tarballURL: tarballURL,
                    expectedIntegrity: expectedIntegrity,
                    expectedShasum: expectedShasum,
                    isOptional: true,
                    isShimmed: false,
                    shimTarget: nil,
                    cacheDirectory: nil,
                    reusedFromCache: false,
                    skippedOptional: true
                )
            }
            throw NpmInstallerError.registryHTTPError(package: packageName, statusCode: httpResp.statusCode)
        }

        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: downloadedFileURL.path),
           let fileSize = attrs[.size] as? NSNumber,
           fileSize.int64Value > maxCompressedTarballBytes
        {
            throw NpmInstallerError.downloadFailed(
                url: tarballURL.absoluteString,
                reason: "Tarball exceeds maximum compressed size of 100 MiB."
            )
        }

        let tmpDir = (metadataCacheRoot as NSString).appendingPathComponent("_tmp")
        try fm.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        let tempTgzPath = (tmpDir as NSString).appendingPathComponent("\(UUID().uuidString).tgz")
        let stagingDir = (tmpDir as NSString).appendingPathComponent("extract-\(UUID().uuidString)")
        try fm.createDirectory(atPath: stagingDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(atPath: tempTgzPath)
            try? fm.removeItem(atPath: stagingDir)
        }

        let sriTokens = (expectedIntegrity ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
        let sha512Expected = sriTokens.first(where: { $0.hasPrefix("sha512-") })
        let needsSHA1Fallback = (sha512Expected == nil) && (expectedShasum?.isEmpty == false)

        if sha512Expected == nil && !needsSHA1Fallback {
            throw NpmInstallerError.missingIntegrity(package: packageName)
        }

        let tempTgzURL = URL(fileURLWithPath: tempTgzPath)
        _ = fm.createFile(atPath: tempTgzPath, contents: nil)
        let inputHandle = try FileHandle(forReadingFrom: downloadedFileURL)
        let outputHandle = try FileHandle(forWritingTo: tempTgzURL)
        var handlesClosed = false
        defer {
            if !handlesClosed {
                try? inputHandle.close()
                try? outputHandle.close()
            }
        }

        var sha512Hasher = SHA512()
        var sha1Hasher: Insecure.SHA1? = needsSHA1Fallback ? Insecure.SHA1() : nil
        var copiedBytes: Int64 = 0
        let chunkSize = 64 * 1024

        var stopCopying = false
        while !stopCopying {
            try autoreleasepool {
                guard let chunk = try inputHandle.read(upToCount: chunkSize), !chunk.isEmpty else {
                    stopCopying = true
                    return
                }
                copiedBytes += Int64(chunk.count)
                if copiedBytes > maxCompressedTarballBytes {
                    throw NpmInstallerError.downloadFailed(
                        url: tarballURL.absoluteString,
                        reason: "Tarball exceeds maximum compressed size of 100 MiB."
                    )
                }
                sha512Hasher.update(data: chunk)
                sha1Hasher?.update(data: chunk)
                try outputHandle.write(contentsOf: chunk)
            }
        }

        try inputHandle.close()
        try outputHandle.close()
        handlesClosed = true

        let sha512Digest = sha512Hasher.finalize()
        let actualSRI = "sha512-" + Data(sha512Digest).base64EncodedString()
        let sha512Hex = sha512Digest.map { String(format: "%02x", $0) }.joined()

        if let sha512Expected {
            if sha512Expected != actualSRI {
                throw NpmInstallerError.integrityMismatch(
                    package: packageName,
                    expected: sha512Expected,
                    actual: actualSRI
                )
            }
        } else if let expectedShasum, !expectedShasum.isEmpty, let sha1Digest = sha1Hasher?.finalize() {
            let actualSha1 = sha1Digest.map { String(format: "%02x", $0) }.joined()
            if actualSha1 != expectedShasum.lowercased() {
                throw NpmInstallerError.integrityMismatch(
                    package: packageName,
                    expected: expectedShasum,
                    actual: actualSha1
                )
            }
        } else {
            throw NpmInstallerError.missingIntegrity(package: packageName)
        }

        let storeDir = sharedPackageStorePath(
            storeRoot: packageStoreRoot,
            sha512Hex: sha512Hex,
            packageName: packageName,
            version: version
        )
        let marker = (storeDir as NSString).appendingPathComponent(".vibearbor-complete")
        if fm.fileExists(atPath: marker) {
            return ResolvedDownload(
                cacheKey: cacheKey,
                packageName: packageName,
                version: version,
                tarballURL: tarballURL,
                expectedIntegrity: expectedIntegrity,
                expectedShasum: expectedShasum,
                isOptional: isOptional,
                isShimmed: false,
                shimTarget: nil,
                cacheDirectory: storeDir,
                reusedFromCache: true,
                skippedOptional: false
            )
        }

        let extractResult = await archiveExtractor.extractNpmTarballAsync(
            tgzPath: tempTgzPath,
            destDir: stagingDir,
            isOptional: isOptional
        )

        switch extractResult.status {
        case "ok":
            let storeParent = (storeDir as NSString).deletingLastPathComponent
            try fm.createDirectory(atPath: storeParent, withIntermediateDirectories: true)
            try Data("ok".utf8).write(to: URL(fileURLWithPath: (stagingDir as NSString).appendingPathComponent(".vibearbor-complete")))
            if !fm.fileExists(atPath: marker) {
                try? fm.removeItem(atPath: storeDir)
                do {
                    try fm.moveItem(atPath: stagingDir, toPath: storeDir)
                } catch {
                    if !fm.fileExists(atPath: marker) {
                        throw error
                    }
                }
            }
            return ResolvedDownload(
                cacheKey: cacheKey,
                packageName: packageName,
                version: version,
                tarballURL: tarballURL,
                expectedIntegrity: expectedIntegrity,
                expectedShasum: expectedShasum,
                isOptional: isOptional,
                isShimmed: false,
                shimTarget: nil,
                cacheDirectory: storeDir,
                reusedFromCache: false,
                skippedOptional: false
            )
        case "skipped_optional":
            return ResolvedDownload(
                cacheKey: cacheKey,
                packageName: packageName,
                version: version,
                tarballURL: tarballURL,
                expectedIntegrity: expectedIntegrity,
                expectedShasum: expectedShasum,
                isOptional: isOptional,
                isShimmed: false,
                shimTarget: nil,
                cacheDirectory: nil,
                reusedFromCache: false,
                skippedOptional: true
            )
        case "blocked", "blocked_native":
            if isOptional {
                return ResolvedDownload(
                    cacheKey: cacheKey,
                    packageName: packageName,
                    version: version,
                    tarballURL: tarballURL,
                    expectedIntegrity: expectedIntegrity,
                    expectedShasum: expectedShasum,
                    isOptional: true,
                    isShimmed: false,
                    shimTarget: nil,
                    cacheDirectory: nil,
                    reusedFromCache: false,
                    skippedOptional: true
                )
            }
            throw NpmInstallerError.blockedNativeBinary(
                package: packageName,
                files: extractResult.blockedFiles,
                reason: extractResult.reason ?? "Native executable binaries are not supported on iPadOS."
            )
        default:
            if isOptional {
                return ResolvedDownload(
                    cacheKey: cacheKey,
                    packageName: packageName,
                    version: version,
                    tarballURL: tarballURL,
                    expectedIntegrity: expectedIntegrity,
                    expectedShasum: expectedShasum,
                    isOptional: true,
                    isShimmed: false,
                    shimTarget: nil,
                    cacheDirectory: nil,
                    reusedFromCache: false,
                    skippedOptional: true
                )
            }
            throw NpmInstallerError.extractionFailed(
                package: packageName,
                reason: extractResult.reason ?? "Extraction returned status '\(extractResult.status)'."
            )
        }
    }
}

private actor InstallSessionState {
    struct PlannedPackage: Sendable {
        let installName: String
        let realPackageName: String
        let versionMeta: AbbreviatedVersion
        let installRelativePath: String // e.g. "node_modules/zod" or "packages/app/node_modules/zod"
        let isOptional: Bool
        let isShimmed: Bool
        let shimTarget: String?
    }

    private let projectRoot: URL
    private let cacheRoot: String
    private let packageStoreRoot: String
    private let npmrc: NpmrcConfig
    private let urlSession: URLSession
    private let archiveExtractor: any PackageArchiveExtracting
    private let fileMaterializer: FileMaterializer
    private let metadataClient: RegistryMetadataClient
    private let lockPins: LockPins
    private let existingLockfile: BunLockfileDocument?
    private let workspacesByName: [String: WorkspaceManifest]
    private let frozenLockfile: Bool
    private let production: Bool
    private let onProgress: (@Sendable (NpmInstallProgress) -> Void)?

    private var plannedByInstallPath: [String: PlannedPackage] = [:]
    private var hoistedInstallPathByName: [String: String] = [:] // installName -> installRelativePath
    private var downloadsByCacheKey: [String: ResolvedDownload] = [:]
    private var shimmedPackages = Set<String>()
    private var skippedOptionalPackages = Set<String>()
    private var warnings: [String] = []
    private var skippedLifecycleScriptCount = 0
    private var newlyMaterializedCount = 0
    private var visitedResolutions = Set<String>()

    init(
        projectRoot: URL,
        cacheRoot: String,
        packageStoreRoot: String,
        npmrc: NpmrcConfig,
        urlSession: URLSession,
        archiveExtractor: any PackageArchiveExtracting,
        fileMaterializer: FileMaterializer,
        lockPins: LockPins,
        existingLockfile: BunLockfileDocument?,
        workspacesByName: [String: WorkspaceManifest],
        frozenLockfile: Bool,
        production: Bool,
        onProgress: (@Sendable (NpmInstallProgress) -> Void)? = nil
    ) {
        self.projectRoot = projectRoot
        self.cacheRoot = cacheRoot
        self.packageStoreRoot = packageStoreRoot
        self.npmrc = npmrc
        self.urlSession = urlSession
        self.archiveExtractor = archiveExtractor
        self.fileMaterializer = fileMaterializer
        self.metadataClient = RegistryMetadataClient(cacheRoot: cacheRoot, npmrc: npmrc, urlSession: urlSession)
        self.lockPins = lockPins
        self.existingLockfile = existingLockfile
        self.workspacesByName = workspacesByName
        self.frozenLockfile = frozenLockfile
        self.production = production
        self.onProgress = onProgress
    }

    func clearMetadataMemoryCache() async {
        await metadataClient.clearMemoryCache()
    }

    func resolveProject(rootManifest: PackageManifest, workspaces: [WorkspaceManifest]) async throws {
        var queue: [(installName: String, spec: String, baseRelativeDir: String, isOptional: Bool)] = []

        func enqueueDeps(from manifest: PackageManifest, baseRelativeDir: String) {
            for (pkg, spec) in (manifest.dependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
                queue.append((pkg, spec, baseRelativeDir, false))
            }
            if !production {
                for (pkg, spec) in (manifest.devDependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
                    queue.append((pkg, spec, baseRelativeDir, false))
                }
            }
            for (pkg, spec) in (manifest.optionalDependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
                queue.append((pkg, spec, baseRelativeDir, true))
            }
        }

        enqueueDeps(from: rootManifest, baseRelativeDir: "")
        for ws in workspaces {
            enqueueDeps(from: ws.manifest, baseRelativeDir: ws.relativePath)
        }

        var resolvedCount = 0
        do {
            while !queue.isEmpty {
                let item = queue.removeFirst()
                let children = try await resolveSingleDependency(
                    installName: item.installName,
                    rawSpec: item.spec,
                    requesterBaseRel: item.baseRelativeDir,
                    isOptional: item.isOptional
                )
                queue.append(contentsOf: children)
                resolvedCount += 1
                let estimatedTotal = max(resolvedCount, resolvedCount + queue.count)
                onProgress?(NpmInstallProgress(
                    phase: .resolving,
                    packageName: item.installName,
                    completed: resolvedCount,
                    total: estimatedTotal
                ))
            }
            await metadataClient.clearMemoryCache()
        } catch {
            await metadataClient.clearMemoryCache()
            throw error
        }
    }

    private func resolveSingleDependency(
        installName: String,
        rawSpec: String,
        requesterBaseRel: String,
        isOptional: Bool
    ) async throws -> [(installName: String, spec: String, baseRelativeDir: String, isOptional: Bool)] {
        guard NpmInstaller.isSafePackageName(installName) else {
            if BunShimResolver.isBlockedNativeAddon(filename: installName) {
                if isOptional {
                    skippedOptionalPackages.insert(installName)
                    return []
                }
                throw NpmInstallerError.blockedNativeBinary(
                    package: installName,
                    files: [installName],
                    reason: BunShimResolver.nativeAddonErrorMessage(for: installName)
                )
            }
            throw NpmInstallerError.invalidPackageName(installName)
        }

        if BunShimResolver.isBlockedNativeAddon(filename: installName) || BunShimResolver.isBlockedNativeAddon(filename: rawSpec) {
            if isOptional {
                skippedOptionalPackages.insert(installName)
                return []
            }
            throw NpmInstallerError.blockedNativeBinary(
                package: installName,
                files: [installName],
                reason: BunShimResolver.nativeAddonErrorMessage(for: installName)
            )
        }

        let parsedSpec = SemverDependencySpec.parse(rawSpec)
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
            if let localWS = workspacesByName[installName] {
                let wsVer = localWS.manifest.version.flatMap(SemverVersion.parse)
                if !wsSpec.matches(workspaceVersion: wsVer) {
                    throw NpmInstallerError.versionNotFound(package: installName, spec: rawSpec)
                }
                return []
            }
            targetPackageName = installName
            effectiveRangeString = wsSpec.resolvedRange(forWorkspaceVersion: nil).raw
        case let .semver(range):
            if workspacesByName[installName] != nil,
               let wsVer = workspacesByName[installName]?.manifest.version.flatMap(SemverVersion.parse),
               range.satisfies(wsVer)
            {
                return []
            }
            targetPackageName = installName
            effectiveRangeString = rawSpec
        case let .distTag(tag):
            targetPackageName = installName
            effectiveRangeString = tag
        }

        // Skip incompatible platform optional native packages before any network fetch.
        if isOptional && BunShimResolver.isPlatformOptionalNativePackage(targetPackageName) {
            skippedOptionalPackages.insert(targetPackageName)
            return []
        }

        // Built-in shim (`better-sqlite3`, `sqlite3` -> `bun:sqlite`)
        if let rewrite = BunShimResolver.rewriteTable[targetPackageName], rewrite.replacementPackage == "bun:sqlite" {
            shimmedPackages.insert(targetPackageName)
            warnings.append("\(targetPackageName) -> bun:sqlite: \(rewrite.reason)")
            let installRel = Self.makeInstallRelativePath(baseRel: "", installName: installName)
            if plannedByInstallPath[installRel] == nil {
                plannedByInstallPath[installRel] = PlannedPackage(
                    installName: installName,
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
                        dist: nil
                    ),
                    installRelativePath: installRel,
                    isOptional: isOptional,
                    isShimmed: true,
                    shimTarget: "bun:sqlite"
                )
            }
            return []
        }

        // Build-time shimmed or skipped native packages (`@tailwindcss/oxide`, `esbuild`, `rolldown`, `fsevents`, etc.)
        if let shimOrSkip = BunShimResolver.isBuildTimeShimmedOrSkippedPackage(targetPackageName) {
            if isOptional || shimOrSkip.skipped {
                if isOptional {
                    skippedOptionalPackages.insert(targetPackageName)
                } else {
                    shimmedPackages.insert(targetPackageName)
                }
                warnings.append("\(targetPackageName): \(shimOrSkip.reason)")
                return []
            } else {
                shimmedPackages.insert(targetPackageName)
                warnings.append("\(targetPackageName): \(shimOrSkip.reason)")
                let installRel = Self.makeInstallRelativePath(baseRel: "", installName: installName)
                if plannedByInstallPath[installRel] == nil {
                    plannedByInstallPath[installRel] = PlannedPackage(
                        installName: installName,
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
                            dist: nil
                        ),
                        installRelativePath: installRel,
                        isOptional: isOptional,
                        isShimmed: true,
                        shimTarget: BunShimResolver.rewriteTable[targetPackageName]?.replacementPackage
                    )
                }
                return []
            }
        }

        let visitKey = "\(requesterBaseRel)|\(installName)|\(targetPackageName)|\(effectiveRangeString)"
        if visitedResolutions.contains(visitKey) {
            return []
        }
        visitedResolutions.insert(visitKey)

        // Check if the nearest enclosing ancestor node_modules scope already resolves a compatible version.
        if let range = SemverRange.parse(effectiveRangeString) {
            for scopeBase in Self.ancestorScopeBases(for: requesterBaseRel) {
                let candidateRel = Self.makeInstallRelativePath(baseRel: scopeBase, installName: installName)
                if let existing = plannedByInstallPath[candidateRel] {
                    if existing.realPackageName == targetPackageName,
                       let parsedVersion = SemverVersion.parse(existing.versionMeta.version),
                       range.satisfies(parsedVersion)
                    {
                        return []
                    }
                    // Nearest enclosing node_modules/<installName> shadows outer scopes in Node resolution.
                    break
                }
            }
        }

        let metadata: AbbreviatedPackageMetadata
        do {
            metadata = try await metadataClient.fetchMetadata(for: targetPackageName)
        } catch {
            if isOptional {
                skippedOptionalPackages.insert(targetPackageName)
                warnings.append("Skipped optional dependency '\(targetPackageName)': \(error.localizedDescription)")
                return []
            }
            throw error
        }

        let pins = lockPins.versionsByPackage[targetPackageName] ?? []
        if frozenLockfile && pins.isEmpty {
            throw NpmInstallerError.frozenLockfileViolation(
                "Package '\(targetPackageName)' is missing from lockfile under --frozen-lockfile."
            )
        }

        guard let chosen = NpmInstaller.selectBestVersion(in: metadata, spec: effectiveRangeString, pinnedVersions: pins) else {
            if isOptional {
                skippedOptionalPackages.insert(targetPackageName)
                return []
            }
            throw NpmInstallerError.versionNotFound(package: targetPackageName, spec: rawSpec)
        }

        if frozenLockfile,
           let parsedChosen = SemverVersion.parse(chosen.version),
           !pins.contains(parsedChosen)
        {
            throw NpmInstallerError.frozenLockfileViolation(
                "Resolved version \(chosen.version) for '\(targetPackageName)' does not match locked version(s)."
            )
        }

        // For non-semver specs (e.g. dist-tags), also check enclosing ancestor scopes against the resolved version.
        for scopeBase in Self.ancestorScopeBases(for: requesterBaseRel) {
            let candidateRel = Self.makeInstallRelativePath(baseRel: scopeBase, installName: installName)
            if let existing = plannedByInstallPath[candidateRel] {
                if existing.realPackageName == targetPackageName,
                   existing.versionMeta.version == chosen.version
                {
                    return []
                }
                break
            }
        }

        if isOptional && BunShimResolver.isPlatformOptionalNativePackage(
            targetPackageName,
            os: chosen.os,
            cpu: chosen.cpu,
            libc: chosen.libc
        ) {
            skippedOptionalPackages.insert(targetPackageName)
            return []
        }

        let targetInstallRel: String
        if hoistedInstallPathByName[installName] == nil {
            targetInstallRel = Self.makeInstallRelativePath(baseRel: "", installName: installName)
            hoistedInstallPathByName[installName] = targetInstallRel
        } else {
            // Incompatible version with root hoist: nest inside the requesting workspace or parent package.
            targetInstallRel = Self.makeInstallRelativePath(baseRel: requesterBaseRel, installName: installName)
        }

        let depth = Self.nestingDepth(of: targetInstallRel)
        if depth > NpmInstaller.maxNestingDepth {
            throw NpmInstallerError.maxNestingDepthExceeded(package: targetPackageName, depth: depth)
        }

        if let existing = plannedByInstallPath[targetInstallRel],
           existing.realPackageName == targetPackageName,
           existing.versionMeta.version == chosen.version
        {
            return []
        }

        plannedByInstallPath[targetInstallRel] = PlannedPackage(
            installName: installName,
            realPackageName: targetPackageName,
            versionMeta: chosen,
            installRelativePath: targetInstallRel,
            isOptional: isOptional,
            isShimmed: false,
            shimTarget: nil
        )

        let optDepKeys = Set((chosen.optionalDependencies ?? [:]).keys)
        var children: [(installName: String, spec: String, baseRelativeDir: String, isOptional: Bool)] = []
        for (depName, depSpec) in (chosen.dependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
            if optDepKeys.contains(depName) { continue }
            children.append((depName, depSpec, targetInstallRel, isOptional))
        }
        for (peerName, peerSpec) in (chosen.peerDependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
            if chosen.peerDependenciesMeta?[peerName]?.optional != true {
                children.append((peerName, peerSpec, targetInstallRel, isOptional))
            }
        }
        for (optName, optSpec) in (chosen.optionalDependencies ?? [:]).sorted(by: { $0.key < $1.key }) {
            children.append((optName, optSpec, targetInstallRel, true))
        }
        return children
    }

    func materializeAll() async throws {
        // Deduplicate external tarball downloads by (realPackageName@version#integrity).
        var uniqueSpecs: [String: PlannedPackage] = [:]
        for pkg in plannedByInstallPath.values where !pkg.isShimmed {
            let key = "\(pkg.realPackageName)@\(pkg.versionMeta.version)#\(pkg.versionMeta.dist?.integrity ?? pkg.versionMeta.dist?.shasum ?? "")"
            if uniqueSpecs[key] == nil {
                uniqueSpecs[key] = pkg
            }
        }

        let tasks = Array(uniqueSpecs.values).sorted { $0.realPackageName < $1.realPackageName }
        let results = try await downloadAndExtractBounded(tasks: tasks)
        for res in results {
            downloadsByCacheKey[res.cacheKey] = res
            if res.skippedOptional {
                skippedOptionalPackages.insert(res.packageName)
            }
        }

        // Materialize workspace symlinks inside node_modules/ for local workspace packages.
        let fm = FileManager.default
        let rootNodeModules = projectRoot.appendingPathComponent("node_modules", isDirectory: true)
        try fm.createDirectory(at: rootNodeModules, withIntermediateDirectories: true)

        for (wsName, wsManifest) in workspacesByName.sorted(by: { $0.key < $1.key }) {
            guard NpmInstaller.isSafePackageName(wsName) else { continue }
            let linkURL = NpmInstaller.packageInstallURL(nodeModulesURL: rootNodeModules, packageName: wsName)
            let parentDir = linkURL.deletingLastPathComponent()
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: linkURL.path) || (try? fm.attributesOfItem(atPath: linkURL.path)) != nil {
                try? fm.removeItem(at: linkURL)
            }
            let relativeTarget = Self.relativePath(from: parentDir, to: wsManifest.url)
            try? fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: relativeTarget)
        }

        // Materialize all planned packages into their respective node_modules locations.
        let plannedList = plannedByInstallPath.values.sorted(by: { $0.installRelativePath < $1.installRelativePath })
        newlyMaterializedCount = 0

        for (index, pkg) in plannedList.enumerated() {
            onProgress?(NpmInstallProgress(
                phase: .linking,
                packageName: pkg.installName,
                completed: index + 1,
                total: plannedList.count
            ))

            let destURL = projectRoot.appendingPathComponent(pkg.installRelativePath, isDirectory: true)
            if pkg.isShimmed {
                if !NpmInstaller.hasMatchingShimOnDisk(
                    installName: pkg.installName,
                    version: pkg.versionMeta.version,
                    destURL: destURL
                ) {
                    try Self.writeShimPackage(pkg: pkg, destURL: destURL)
                    newlyMaterializedCount += 1
                }
                continue
            }

            let cacheKey = "\(pkg.realPackageName)@\(pkg.versionMeta.version)#\(pkg.versionMeta.dist?.integrity ?? pkg.versionMeta.dist?.shasum ?? "")"
            guard let download = downloadsByCacheKey[cacheKey] else { continue }
            if download.skippedOptional {
                continue
            }
            guard let cacheDir = download.cacheDirectory else { continue }

            if !NpmInstaller.hasMatchingInstalledPackageOnDisk(
                destURL: destURL,
                expectedName: pkg.realPackageName,
                expectedVersion: pkg.versionMeta.version
            ) {
                try fileMaterializer.materializeDirectory(
                    from: URL(fileURLWithPath: cacheDir, isDirectory: true),
                    to: destURL,
                    confinementRoot: destURL
                )
                newlyMaterializedCount += 1
            }

            // Count lifecycle scripts without executing any.
            let scriptsCount = NpmInstaller.countLifecycleScripts(in: pkg.versionMeta, extractedDir: destURL)
            skippedLifecycleScriptCount += scriptsCount
        }
    }

    private func downloadAndExtractBounded(tasks: [PlannedPackage]) async throws -> [ResolvedDownload] {
        guard !tasks.isEmpty else { return [] }

        let session = urlSession
        let extractor = archiveExtractor
        let npmrcConfig = npmrc
        let cacheBase = cacheRoot
        let storeBase = packageStoreRoot
        let avail: Int = {
            #if os(iOS) && canImport(os)
            return Int(os_proc_available_memory())
            #else
            return 0
            #endif
        }()
        let limit = (avail > 0 && avail < 256 * 1024 * 1024) ? 2 : min(NpmInstaller.maxConcurrentDownloads, 4)

        let progressCallback = onProgress
        var completedCount = 0
        let totalCount = tasks.count

        return try await withThrowingTaskGroup(of: ResolvedDownload.self) { group in
            var results: [ResolvedDownload] = []
            results.reserveCapacity(totalCount)
            var nextIndex = 0

            func enqueueNext() {
                guard nextIndex < tasks.count else { return }
                let pkg = tasks[nextIndex]
                nextIndex += 1
                group.addTask {
                    try await Self.downloadAndExtractOne(
                        pkg: pkg,
                        cacheRoot: cacheBase,
                        packageStoreRoot: storeBase,
                        npmrc: npmrcConfig,
                        urlSession: session,
                        archiveExtractor: extractor
                    )
                }
            }

            for _ in 0..<min(limit, tasks.count) {
                enqueueNext()
            }

            while let finished = try await group.next() {
                results.append(finished)
                completedCount += 1
                progressCallback?(NpmInstallProgress(
                    phase: .downloading,
                    packageName: finished.packageName,
                    completed: completedCount,
                    total: totalCount
                ))
                enqueueNext()
            }

            return results
        }
    }

    private static func downloadAndExtractOne(
        pkg: PlannedPackage,
        cacheRoot: String,
        packageStoreRoot: String,
        npmrc: NpmrcConfig,
        urlSession: URLSession,
        archiveExtractor: any PackageArchiveExtracting
    ) async throws -> ResolvedDownload {
        try await NpmInstaller.downloadAndExtractShared(
            packageName: pkg.realPackageName,
            version: pkg.versionMeta.version,
            tarballString: pkg.versionMeta.dist?.tarball,
            expectedIntegrity: pkg.versionMeta.dist?.integrity,
            expectedShasum: pkg.versionMeta.dist?.shasum,
            isOptional: pkg.isOptional,
            metadataCacheRoot: cacheRoot,
            packageStoreRoot: packageStoreRoot,
            npmrc: npmrc,
            urlSession: urlSession,
            archiveExtractor: archiveExtractor
        )
    }

    func writeOutputs(
        rootManifest: PackageManifest,
        workspaceMap: [String: String],
        workspaceNameByPath: [String: String],
        currentWorkspaces: [String: BunLockfileWorkspace],
        initialWarnings: [String]
    ) throws -> InstallDetails {
        var allWarnings = initialWarnings + warnings
        if skippedLifecycleScriptCount > 0 {
            allWarnings.append(
                "Skipped \(skippedLifecycleScriptCount) lifecycle script(s)."
            )
        }

        let fm = FileManager.default
        let rootNodeModules = projectRoot.appendingPathComponent("node_modules", isDirectory: true)
        try fm.createDirectory(at: rootNodeModules, withIntermediateDirectories: true)

        var bins: [String: String] = [:]
        var lockPackages: [String: BunLockfilePackageEntry] = [:]
        var resolvedNonShimmedPackages: [(realName: String, version: SemverVersion)] = []
        var installedByInstallName: [String: String] = [:]
        var installedCount = 0

        for (wsName, wsManifest) in workspacesByName.sorted(by: { $0.key < $1.key }) {
            lockPackages[wsName] = .workspace(identifier: "\(wsName)@workspace:\(wsManifest.relativePath)")
        }

        for (installRelPath, pkg) in plannedByInstallPath {
            let cacheKey = "\(pkg.realPackageName)@\(pkg.versionMeta.version)#\(pkg.versionMeta.dist?.integrity ?? pkg.versionMeta.dist?.shasum ?? "")"
            let download = downloadsByCacheKey[cacheKey]
            if download?.skippedOptional == true {
                continue
            }

            installedCount += 1

            let lockKey = BunLockfileCodec.lockfilePackageKey(
                forInstallPath: installRelPath,
                workspaceNameByPath: workspaceNameByPath
            )

            // Collect bin entries (from hoisted/root node_modules packages, or all installed packages).
            let pkgDirURL = projectRoot.appendingPathComponent(installRelPath, isDirectory: true)
            var rawBins = pkg.versionMeta.bin?.resolvedEntries(packageName: pkg.installName) ?? [:]
            if rawBins.isEmpty && !pkg.isShimmed {
                let extractedPkgJSON = pkgDirURL.appendingPathComponent("package.json")
                if let data = try? Data(contentsOf: extractedPkgJSON),
                   let manifest = try? JSONDecoder().decode(PackageManifest.self, from: data),
                   let diskBin = manifest.bin
                {
                    rawBins = diskBin.resolvedEntries(packageName: pkg.installName)
                }
            }
            let pkgBins = pkg.isShimmed
                ? rawBins
                : NpmInstaller.validatedBinEntries(rawEntries: rawBins, in: pkgDirURL)
            let isRootHoisted = (installRelPath == "node_modules/\(pkg.installName)")
            if isRootHoisted {
                if pkg.isShimmed {
                    let preservedVersion = existingLockfile?.packages[lockKey]?.parsedNameAndVersion?.version.description
                    installedByInstallName[pkg.installName] = preservedVersion ?? pkg.versionMeta.version
                } else {
                    installedByInstallName[pkg.installName] = pkg.versionMeta.version
                }
            }
            for (binName, relTarget) in pkgBins {
                // Prefer top-level root node_modules bins over nested ones.
                let fullTarget = "\(installRelPath)/\(relTarget)"
                if bins[binName] == nil || isRootHoisted {
                    bins[binName] = fullTarget
                }
            }

            if pkg.isShimmed {
                if let preserved = existingLockfile?.packages[lockKey] {
                    lockPackages[lockKey] = preserved
                }
            } else {
                if let parsedVer = SemverVersion.parse(pkg.versionMeta.version) {
                    resolvedNonShimmedPackages.append((realName: pkg.realPackageName, version: parsedVer))
                }
                let optionalPeers = (pkg.versionMeta.peerDependenciesMeta ?? [:])
                    .filter { $0.value.optional == true }
                    .map(\.key)
                    .sorted()
                let meta = BunLockfilePackageMetadata(
                    dependencies: pkg.versionMeta.dependencies ?? [:],
                    optionalDependencies: pkg.versionMeta.optionalDependencies ?? [:],
                    peerDependencies: pkg.versionMeta.peerDependencies ?? [:],
                    optionalPeers: optionalPeers,
                    bin: pkgBins,
                    os: pkg.versionMeta.os ?? [],
                    cpu: pkg.versionMeta.cpu ?? []
                )
                lockPackages[lockKey] = .registry(
                    identifier: "\(pkg.realPackageName)@\(pkg.versionMeta.version)",
                    registry: "",
                    metadata: meta,
                    integrity: pkg.versionMeta.dist?.integrity ?? ""
                )
            }
        }

        let reusedCount = downloadsByCacheKey.values.filter { $0.reusedFromCache && !$0.skippedOptional }.count

        // Write node_modules/.vibearbor-bins.json (never executable .bin/* scripts).
        let binsFileURL = rootNodeModules.appendingPathComponent(".vibearbor-bins.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let binsData = try encoder.encode(bins)
        try binsData.write(to: binsFileURL, options: .atomic)

        let lockfileURL = projectRoot.appendingPathComponent("bun.lock")
        let shouldPreserveExisting: Bool
        if let existingLockfile {
            shouldPreserveExisting = frozenLockfile || BunLockfileCodec.isExistingLockfileUpToDate(
                existing: existingLockfile,
                currentWorkspaces: currentWorkspaces,
                resolvedNonShimmedPackages: resolvedNonShimmedPackages
            )
        } else {
            shouldPreserveExisting = false
        }

        if !shouldPreserveExisting {
            onProgress?(NpmInstallProgress(
                phase: .savingLockfile,
                packageName: nil,
                completed: 0,
                total: 1
            ))
            let document = BunLockfileDocument(
                lockfileVersion: existingLockfile?.lockfileVersion ?? 1,
                configVersion: existingLockfile?.configVersion,
                workspaces: currentWorkspaces,
                packages: lockPackages,
                hasWorkspacesSection: true
            )
            let lockData = try BunLockfileCodec.serialize(document)
            try lockData.write(to: lockfileURL, options: .atomic)
        }

        var declaredRootKeys = Set((rootManifest.dependencies ?? [:]).keys)
        if !production {
            declaredRootKeys.formUnion((rootManifest.devDependencies ?? [:]).keys)
        }
        declaredRootKeys.formUnion((rootManifest.optionalDependencies ?? [:]).keys)
        let directDependencies: [(name: String, version: String)] = declaredRootKeys.sorted().compactMap { name in
            guard let version = installedByInstallName[name] else { return nil }
            return (name: name, version: version)
        }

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
            didWriteLockfile: !shouldPreserveExisting,
            directDependencies: directDependencies,
            newlyMaterializedCount: newlyMaterializedCount
        )
    }

    // MARK: - Filesystem Materialization Helpers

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

    private static func writeShimPackage(pkg: PlannedPackage, destURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destURL.path) {
            try fm.removeItem(at: destURL)
        }
        try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
        try BunShimResolver.writeShimPackageFiles(
            installName: pkg.installName,
            version: pkg.versionMeta.version,
            shimTarget: pkg.shimTarget,
            destURL: destURL
        )
    }

    private static func relativePath(from baseDir: URL, to target: URL) -> String {
        FileMaterializer.relativePath(from: baseDir, to: target)
    }
}
