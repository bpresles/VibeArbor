import Darwin
import Foundation
import VibeArborContracts

/// Computes disk usage for runtime caches/PGlite data, performs isolated cache purges,
/// and builds anonymized diagnostics payloads free of secrets and local filesystem paths.
public struct RuntimeMaintenanceService: Sendable {
    private let internalRootURL: URL
    private let bunInstallCacheURL: URL
    private let bunPrebundledShimsURL: URL
    private let pgliteRootURL: URL
    private let reposURL: URL
    private let worktreesURL: URL

    public init(
        appGroupContainer: AppGroupContainer = AppGroupContainer(),
        bunInstallCacheURL: URL? = nil,
        bunPrebundledShimsURL: URL? = nil,
        pgliteRootURL: URL? = nil,
        reposURL: URL? = nil,
        worktreesURL: URL? = nil
    ) {
        let layout = appGroupContainer.layoutURLs()
        self.internalRootURL = layout.internalRoot
        self.bunInstallCacheURL = bunInstallCacheURL ?? layout.bunInstallCache
        self.bunPrebundledShimsURL = bunPrebundledShimsURL ?? layout.bunPrebundledShims
        self.pgliteRootURL = pgliteRootURL ?? layout.internalRoot.appendingPathComponent("pglite", isDirectory: true)
        self.reposURL = reposURL ?? layout.repos
        self.worktreesURL = worktreesURL ?? layout.worktrees
    }

    /// Measures disk usage of Bun install cache, prebundled shims, and PGlite data without following symlinks.
    public func computeCacheSummary() -> RuntimeCacheSummary {
        let bunStats = Self.measureDirectory(at: bunInstallCacheURL)
        let shimsStats = Self.measureDirectory(at: bunPrebundledShimsURL)

        var pgliteBytes: Int64 = 0
        var pgliteDirs = 0

        if Self.isRealDirectory(at: pgliteRootURL) {
            let rootStats = Self.measureDirectory(at: pgliteRootURL)
            pgliteBytes += rootStats.bytes
            if rootStats.fileCount > 0 || rootStats.bytes > 0 || Self.directoryHasChildren(at: pgliteRootURL) {
                pgliteDirs += 1
            }
        }

        var seenPaths = Set<String>()
        let rootCanonical = pgliteRootURL.standardizedFileURL.path
        seenPaths.insert(rootCanonical)

        for scanRoot in [reposURL, worktreesURL] {
            for pgliteDir in Self.findPGliteDirectories(under: scanRoot, maxDepth: 3) {
                let path = pgliteDir.standardizedFileURL.path
                guard seenPaths.insert(path).inserted else {
                    continue
                }
                let stats = Self.measureDirectory(at: pgliteDir)
                pgliteBytes += stats.bytes
                pgliteDirs += 1
            }
        }

        return RuntimeCacheSummary(
            bunCacheBytes: bunStats.bytes,
            bunCacheFileCount: bunStats.fileCount,
            prebundledShimsBytes: shimsStats.bytes,
            pgliteDataBytes: pgliteBytes,
            pgliteDirectoryCount: pgliteDirs
        )
    }

    /// Removes only the child items inside `bunInstallCache` while preserving the directory inode.
    /// Verifies intermediate parent directories under `internalRoot` are real non-symlink directories.
    /// Returns the number of bytes freed. Never follows symlinks or touches repos, worktrees, db, or omp.
    @discardableResult
    public func purgeBunCache() throws -> Int64 {
        try purgeDirectoryContents(at: bunInstallCacheURL)
    }

    /// Removes only the child items inside `VibeArborInternal.noindex/pglite` while preserving the directory inode.
    /// Verifies intermediate parent directories under `internalRoot` are real non-symlink directories.
    /// Returns the number of bytes freed.
    @discardableResult
    public func purgePGliteData() throws -> Int64 {
        try purgeDirectoryContents(at: pgliteRootURL)
    }

    /// Builds an anonymized diagnostics snapshot from live actors/stores without secrets or local paths.
    public func buildAnonymizedDiagnosticsReport(
        memoryGovernor: MemoryGovernor? = nil,
        telemetryStore: MetricKitTelemetryStore? = nil,
        rtkFilter: (any RTKOutputFiltering)? = nil,
        networkAuditLog: NetworkAuditLog? = nil,
        activeDevServerCount: Int = 0,
        appVersion: String? = nil,
        osVersion: String? = nil,
        now: Date = Date()
    ) async -> DiagnosticsReportPayload {
        let memorySnapshot: MemorySnapshot
        let activeHeavyWorkers: Int
        let maxHeavyWorkers: Int
        let queuedSessions: Int

        if let memoryGovernor {
            memorySnapshot = await memoryGovernor.currentSnapshot()
            activeHeavyWorkers = await memoryGovernor.activeWorkerCount()
            maxHeavyWorkers = memoryGovernor.maxHeavyWorkers
            queuedSessions = await memoryGovernor.queuedWorkerCount()
        } else {
            let physical = ProcessInfo.processInfo.physicalMemory
            memorySnapshot = MemorySnapshot(
                physicalMemoryBytes: physical,
                availableMemoryBytes: physical
            )
            activeHeavyWorkers = 0
            maxHeavyWorkers = memorySnapshot.recommendedMaxHeavyWorkers
            queuedSessions = 0
        }

        let totalJetsamExits: Int
        let latestReport: TelemetryMemoryReport?
        if let telemetryStore {
            totalJetsamExits = await telemetryStore.totalJetsamExits()
            latestReport = await telemetryStore.latestReport()
        } else {
            totalJetsamExits = 0
            latestReport = nil
        }

        return buildAnonymizedDiagnosticsReport(
            memorySnapshot: memorySnapshot,
            activeHeavyWorkers: activeHeavyWorkers,
            maxHeavyWorkers: maxHeavyWorkers,
            queuedSessions: queuedSessions,
            activeDevServerCount: activeDevServerCount,
            totalJetsamExits: totalJetsamExits,
            latestTelemetryReport: latestReport,
            rtkStats: rtkFilter?.stats(),
            networkAuditLog: networkAuditLog,
            appVersion: appVersion,
            osVersion: osVersion,
            now: now
        )
    }

    /// Builds an anonymized diagnostics payload synchronously from explicit snapshots.
    public func buildAnonymizedDiagnosticsReport(
        memorySnapshot: MemorySnapshot,
        activeHeavyWorkers: Int = 0,
        maxHeavyWorkers: Int? = nil,
        queuedSessions: Int = 0,
        activeDevServerCount: Int = 0,
        totalJetsamExits: Int = 0,
        latestTelemetryReport: TelemetryMemoryReport? = nil,
        rtkStats: RTKStatsSnapshot? = nil,
        networkAuditLog: NetworkAuditLog? = nil,
        appVersion: String? = nil,
        osVersion: String? = nil,
        now: Date = Date()
    ) -> DiagnosticsReportPayload {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]

        let resolvedAppVersion = Self.sanitizeDiagnosticLabel(
            appVersion ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        )
        let resolvedOSVersion = Self.sanitizeDiagnosticLabel(
            osVersion ?? ProcessInfo.processInfo.operatingSystemVersionString
        )

        let rtkSummary = rtkStats.map {
            DiagnosticsRTKSummary(
                enabled: $0.enabled,
                commandsFiltered: $0.commandsFiltered,
                rawChars: $0.rawChars,
                compressedChars: $0.compressedChars,
                estimatedTokensSaved: $0.estimatedTokensSaved,
                savingsPercent: $0.savingsPercent.isFinite ? $0.savingsPercent : 0.0
            )
        }

        let auditEntries = networkAuditLog?.entries() ?? []
        let hosts = Self.extractUniqueNormalizedHosts(from: auditEntries, limit: 50)

        return DiagnosticsReportPayload(
            generatedAtISO8601: isoFormatter.string(from: now),
            appVersion: resolvedAppVersion.isEmpty ? "1.0.0" : resolvedAppVersion,
            osVersion: resolvedOSVersion,
            physicalMemoryBytes: memorySnapshot.physicalMemoryBytes,
            availableMemoryBytes: memorySnapshot.availableMemoryBytes,
            memoryTier: memorySnapshot.tier.rawValue,
            activeHeavyWorkers: max(0, activeHeavyWorkers),
            maxHeavyWorkers: max(1, maxHeavyWorkers ?? memorySnapshot.recommendedMaxHeavyWorkers),
            queuedSessions: max(0, queuedSessions),
            activeDevServerCount: max(0, activeDevServerCount),
            totalJetsamExits: max(0, totalJetsamExits),
            latestPeakMemoryBytes: latestTelemetryReport?.peakMemoryUsageBytes ?? 0,
            latestAverageSuspendedBytes: latestTelemetryReport?.averageSuspendedMemoryBytes ?? 0,
            rtkStats: rtkSummary,
            networkAuditCount: auditEntries.count,
            recentNetworkAuditHosts: hosts
        )
    }

    public func encodeDiagnosticsJSON(_ payload: DiagnosticsReportPayload) throws -> Data {
        let sanitizedRTK = payload.rtkStats.map {
            DiagnosticsRTKSummary(
                enabled: $0.enabled,
                commandsFiltered: $0.commandsFiltered,
                rawChars: $0.rawChars,
                compressedChars: $0.compressedChars,
                estimatedTokensSaved: $0.estimatedTokensSaved,
                savingsPercent: $0.savingsPercent.isFinite ? $0.savingsPercent : 0.0
            )
        }
        let sanitizedPayload = DiagnosticsReportPayload(
            generatedAtISO8601: payload.generatedAtISO8601,
            appVersion: payload.appVersion,
            osVersion: payload.osVersion,
            physicalMemoryBytes: payload.physicalMemoryBytes,
            availableMemoryBytes: payload.availableMemoryBytes,
            memoryTier: payload.memoryTier,
            activeHeavyWorkers: payload.activeHeavyWorkers,
            maxHeavyWorkers: payload.maxHeavyWorkers,
            queuedSessions: payload.queuedSessions,
            activeDevServerCount: payload.activeDevServerCount,
            totalJetsamExits: payload.totalJetsamExits,
            latestPeakMemoryBytes: payload.latestPeakMemoryBytes,
            latestAverageSuspendedBytes: payload.latestAverageSuspendedBytes,
            rtkStats: sanitizedRTK,
            networkAuditCount: payload.networkAuditCount,
            recentNetworkAuditHosts: payload.recentNetworkAuditHosts
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(sanitizedPayload)
    }

    // MARK: - Filesystem Helpers (Symlink-Safe)

    private struct DirectorySizeStats {
        var bytes: Int64 = 0
        var fileCount: Int = 0
    }

    private func purgeDirectoryContents(at targetURL: URL) throws -> Int64 {
        guard Self.isRealDirectoryChain(targetURL: targetURL, under: internalRootURL) else {
            return 0
        }
        let freedBytes = Self.measureDirectory(at: targetURL).bytes
        let fm = FileManager.default
        let children = try fm.contentsOfDirectory(at: targetURL, includingPropertiesForKeys: nil, options: [])
        for child in children {
            try fm.removeItem(at: child)
        }
        return freedBytes
    }

    private static func isRealDirectoryChain(targetURL: URL, under ancestorURL: URL) -> Bool {
        let target = targetURL.standardizedFileURL
        let ancestor = ancestorURL.standardizedFileURL
        guard isRealDirectory(at: target) else {
            return false
        }

        let ancestorPrefix = ancestor.path.hasSuffix("/") ? ancestor.path : ancestor.path + "/"
        if target.path == ancestor.path || target.path.hasPrefix(ancestorPrefix) {
            var current = target
            while true {
                guard isRealDirectory(at: current) else {
                    return false
                }
                if current.path == ancestor.path {
                    return true
                }
                let parent = current.deletingLastPathComponent().standardizedFileURL
                if parent.path == current.path {
                    return false
                }
                current = parent
            }
        }

        return isRealDirectory(at: target.deletingLastPathComponent().standardizedFileURL)
    }

    private static func isRealDirectory(at url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            return false
        }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    private static func directoryHasChildren(at url: URL) -> Bool {
        guard isRealDirectory(at: url),
              let children = try? FileManager.default.contentsOfDirectory(atPath: url.path)
        else {
            return false
        }
        return !children.isEmpty
    }

    private static func measureDirectory(at directoryURL: URL) -> DirectorySizeStats {
        guard isRealDirectory(at: directoryURL) else {
            return DirectorySizeStats()
        }

        var result = DirectorySizeStats()
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey]

        guard let children = try? fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: keys, options: []) else {
            return result
        }

        for child in children {
            var st = stat()
            guard lstat(child.path, &st) == 0 else {
                continue
            }
            let fileType = st.st_mode & S_IFMT
            if fileType == S_IFLNK {
                continue
            }
            if let values = try? child.resourceValues(forKeys: Set(keys)), values.isSymbolicLink == true {
                continue
            }

            if fileType == S_IFDIR {
                let sub = measureDirectory(at: child)
                result.bytes += sub.bytes
                result.fileCount += sub.fileCount
            } else if fileType == S_IFREG {
                result.bytes += Int64(max(0, st.st_size))
                result.fileCount += 1
            }
        }

        return result
    }

    private static func findPGliteDirectories(under rootURL: URL, maxDepth: Int) -> [URL] {
        guard isRealDirectory(at: rootURL), maxDepth >= 1 else {
            return []
        }
        var found: [URL] = []
        collectPGliteDirectories(at: rootURL, nextChildDepth: 1, maxDepth: maxDepth, into: &found)
        return found
    }

    private static func collectPGliteDirectories(
        at directoryURL: URL,
        nextChildDepth: Int,
        maxDepth: Int,
        into results: inout [URL]
    ) {
        guard nextChildDepth <= maxDepth else {
            return
        }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey]
        guard let children = try? fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: keys, options: []) else {
            return
        }

        for child in children {
            var st = stat()
            guard lstat(child.path, &st) == 0 else {
                continue
            }
            let fileType = st.st_mode & S_IFMT
            guard fileType == S_IFDIR else {
                continue
            }
            if let values = try? child.resourceValues(forKeys: Set(keys)), values.isSymbolicLink == true {
                continue
            }

            let name = child.lastPathComponent
            if name == ".pglite" {
                results.append(child)
                continue
            }
            if name == ".git" {
                continue
            }
            if nextChildDepth < maxDepth {
                collectPGliteDirectories(
                    at: child,
                    nextChildDepth: nextChildDepth + 1,
                    maxDepth: maxDepth,
                    into: &results
                )
            }
        }
    }

    // MARK: - Diagnostics Sanitization Helpers

    private static func sanitizeDiagnosticLabel(_ raw: String) -> String {
        let stripped = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(String.UnicodeScalarView(stripped))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractUniqueNormalizedHosts(from entries: [NetworkAuditEntry], limit: Int) -> [String] {
        var seen = Set<String>()
        var hosts: [String] = []
        hosts.reserveCapacity(min(entries.count, limit))

        for entry in entries.reversed() {
            let candidate = entry.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? entry.sanitizedURL
                : entry.host
            guard let host = normalizeHostname(from: candidate),
                  seen.insert(host).inserted
            else {
                continue
            }
            hosts.append(host)
            if hosts.count >= limit {
                break
            }
        }

        return hosts
    }

    private static func normalizeHostname(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        // Never leak local filesystem paths or home-relative paths.
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.contains("\\") {
            return nil
        }

        let extractedHost: String?
        if trimmed.contains("://") {
            extractedHost = URLComponents(string: trimmed)?.host
        } else if let comp = URLComponents(string: "https://\(trimmed)"), let host = comp.host {
            extractedHost = host
        } else {
            extractedHost = nil
        }

        guard let host = extractedHost?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !host.isEmpty,
              !host.contains("/"),
              !host.contains("@"),
              !host.contains("?"),
              !host.contains("#"),
              !host.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) })
        else {
            return nil
        }

        return host
    }
}
