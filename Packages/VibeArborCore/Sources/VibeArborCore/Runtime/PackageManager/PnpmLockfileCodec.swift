import Foundation

/// Errors raised when parsing or serializing `pnpm-lock.yaml` (v9.0).
public enum PnpmLockfileCodecError: Error, LocalizedError, Sendable, Equatable {
    case invalidYAML(line: Int, reason: String)
    case unsupportedYAMLFeature(line: Int, reason: String)
    case unsupportedLockfileVersion(String)
    case invalidSchema(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidYAML(line, reason):
            return "Malformed YAML at line \(line): \(reason)"
        case let .unsupportedYAMLFeature(line, reason):
            return "Unsupported YAML feature at line \(line): \(reason)"
        case let .unsupportedLockfileVersion(found):
            return "Unsupported pnpm-lock.yaml lockfileVersion '\(found)': expected '9.0'."
        case let .invalidSchema(reason):
            return "Invalid pnpm-lock.yaml schema: \(reason)"
        }
    }
}

/// Settings block in `pnpm-lock.yaml` v9.0.
public struct PnpmLockfileSettings: Sendable, Equatable {
    public var autoInstallPeers: Bool
    public var excludeLinksFromLockfile: Bool

    public init(
        autoInstallPeers: Bool = true,
        excludeLinksFromLockfile: Bool = true
    ) {
        self.autoInstallPeers = autoInstallPeers
        self.excludeLinksFromLockfile = excludeLinksFromLockfile
    }
}

/// Single dependency entry inside a `pnpm-lock.yaml` v9.0 importer section.
public struct PnpmImporterDependency: Sendable, Equatable {
    public var specifier: String
    public var version: String

    public init(specifier: String, version: String) {
        self.specifier = specifier
        self.version = version
    }
}

/// Importer entry under `importers:` in `pnpm-lock.yaml` v9.0 (`'.'` or workspace relative path).
public struct PnpmLockfileImporter: Sendable, Equatable {
    public var dependencies: [String: PnpmImporterDependency]
    public var devDependencies: [String: PnpmImporterDependency]
    public var optionalDependencies: [String: PnpmImporterDependency]

    public init(
        dependencies: [String: PnpmImporterDependency] = [:],
        devDependencies: [String: PnpmImporterDependency] = [:],
        optionalDependencies: [String: PnpmImporterDependency] = [:]
    ) {
        self.dependencies = dependencies
        self.devDependencies = devDependencies
        self.optionalDependencies = optionalDependencies
    }
}

/// Package metadata entry under `packages:` in `pnpm-lock.yaml` v9.0 (`pkg@ver`).
public struct PnpmLockfilePackage: Sendable, Equatable {
    public var integrity: String?
    public var tarball: String?
    public var engines: [String: String]
    public var os: [String]
    public var cpu: [String]
    public var hasBin: Bool
    public var peerDependencies: [String: String]
    public var peerDependenciesMeta: [String: Bool]

    public init(
        integrity: String? = nil,
        tarball: String? = nil,
        engines: [String: String] = [:],
        os: [String] = [],
        cpu: [String] = [],
        hasBin: Bool = false,
        peerDependencies: [String: String] = [:],
        peerDependenciesMeta: [String: Bool] = [:]
    ) {
        self.integrity = integrity
        self.tarball = tarball
        self.engines = engines
        self.os = os
        self.cpu = cpu
        self.hasBin = hasBin
        self.peerDependencies = peerDependencies
        self.peerDependenciesMeta = peerDependenciesMeta
    }
}

/// Snapshot entry under `snapshots:` in `pnpm-lock.yaml` v9.0 (`pkg@ver` or `pkg@ver(peer@ver)`).
public struct PnpmLockfileSnapshot: Sendable, Equatable {
    public var dependencies: [String: String]
    public var optionalDependencies: [String: String]
    public var transitivePeerDependencies: [String]

    public init(
        dependencies: [String: String] = [:],
        optionalDependencies: [String: String] = [:],
        transitivePeerDependencies: [String] = []
    ) {
        self.dependencies = dependencies
        self.optionalDependencies = optionalDependencies
        self.transitivePeerDependencies = transitivePeerDependencies
    }
}

/// Full typed `pnpm-lock.yaml` v9.0 document.
public struct PnpmLockfileDocument: Sendable, Equatable {
    public var lockfileVersion: String
    public var settings: PnpmLockfileSettings
    public var importers: [String: PnpmLockfileImporter]
    public var packages: [String: PnpmLockfilePackage]
    public var snapshots: [String: PnpmLockfileSnapshot]

    public init(
        lockfileVersion: String = "9.0",
        settings: PnpmLockfileSettings = PnpmLockfileSettings(),
        importers: [String: PnpmLockfileImporter] = [:],
        packages: [String: PnpmLockfilePackage] = [:],
        snapshots: [String: PnpmLockfileSnapshot] = [:]
    ) {
        self.lockfileVersion = lockfileVersion
        self.settings = settings
        self.importers = importers
        self.packages = packages
        self.snapshots = snapshots
    }
}

// MARK: - Minimal Deterministic YAML AST

enum PnpmYAMLValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case string(String)
    case array([PnpmYAMLValue])
    case object([(String, PnpmYAMLValue)])

    static func == (lhs: PnpmYAMLValue, rhs: PnpmYAMLValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null):
            return true
        case let (.bool(a), .bool(b)):
            return a == b
        case let (.string(a), .string(b)):
            return a == b
        case let (.array(a), .array(b)):
            return a == b
        case let (.object(a), .object(b)):
            guard a.count == b.count else { return false }
            return zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        default:
            return false
        }
    }

    var stringValue: String? {
        switch self {
        case let .string(s):
            return s
        case let .bool(b):
            return b ? "true" : "false"
        default:
            return nil
        }
    }

    var boolValue: Bool? {
        switch self {
        case let .bool(b):
            return b
        case let .string(s):
            let lower = s.lowercased()
            if lower == "true" { return true }
            if lower == "false" { return false }
            return nil
        default:
            return nil
        }
    }

    var arrayValue: [PnpmYAMLValue]? {
        if case let .array(arr) = self { return arr }
        return nil
    }

    var objectDictionary: [String: PnpmYAMLValue]? {
        guard case let .object(pairs) = self else { return nil }
        var dict: [String: PnpmYAMLValue] = [:]
        dict.reserveCapacity(pairs.count)
        for (k, v) in pairs {
            dict[k] = v
        }
        return dict
    }
}

/// Pure-Swift deterministic YAML parser & serializer for `pnpm-lock.yaml` v9.0 and `pnpm-workspace.yaml`.
public struct PnpmLockfileCodec: PackageLockfileCodec, Sendable {
    public let kind: PackageManagerKind = .pnpm
    public let filename: String = "pnpm-lock.yaml"

    public init() {}

    // MARK: - PackageLockfileCodec

    public func read(from url: URL) throws -> LockfileGraph {
        let data = try Data(contentsOf: url)
        let doc = try Self.parse(data: data)
        return Self.toLockfileGraph(doc)
    }

    public func write(_ graph: LockfileGraph, to url: URL) throws {
        let doc = Self.fromLockfileGraph(graph)
        let data = try Self.serialize(doc)
        try data.write(to: url, options: .atomic)
    }

    // MARK: - Parsing

    public static func parse(data: Data) throws -> PnpmLockfileDocument {
        guard let text = String(data: data, encoding: .utf8) else {
            throw PnpmLockfileCodecError.invalidYAML(line: 1, reason: "Input is not valid UTF-8.")
        }

        let rootValue = try parseYAML(text)
        guard let root = rootValue.objectDictionary else {
            throw PnpmLockfileCodecError.invalidSchema("Top-level pnpm-lock.yaml value must be a YAML mapping.")
        }

        guard let rawVer = root["lockfileVersion"]?.stringValue else {
            throw PnpmLockfileCodecError.unsupportedLockfileVersion("missing")
        }
        let normalizedVer = rawVer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedVer == "9.0" else {
            throw PnpmLockfileCodecError.unsupportedLockfileVersion(normalizedVer)
        }

        var settings = PnpmLockfileSettings()
        if let settingsVal = root["settings"] {
            guard let settingsDict = settingsVal.objectDictionary else {
                throw PnpmLockfileCodecError.invalidSchema("'settings' must be a mapping.")
            }
            if let autoInstall = settingsDict["autoInstallPeers"]?.boolValue {
                settings.autoInstallPeers = autoInstall
            }
            if let excludeLinks = settingsDict["excludeLinksFromLockfile"]?.boolValue {
                settings.excludeLinksFromLockfile = excludeLinks
            }
        }

        var importers: [String: PnpmLockfileImporter] = [:]
        if let importersVal = root["importers"] {
            guard let importersDict = importersVal.objectDictionary else {
                throw PnpmLockfileCodecError.invalidSchema("'importers' must be a mapping.")
            }
            for (impKey, impVal) in importersDict {
                guard let impObj = impVal.objectDictionary else {
                    throw PnpmLockfileCodecError.invalidSchema("Importer '\(impKey)' must be a mapping.")
                }
                importers[impKey] = PnpmLockfileImporter(
                    dependencies: try parseImporterSection(impObj["dependencies"], section: "dependencies", importer: impKey),
                    devDependencies: try parseImporterSection(impObj["devDependencies"], section: "devDependencies", importer: impKey),
                    optionalDependencies: try parseImporterSection(impObj["optionalDependencies"], section: "optionalDependencies", importer: impKey)
                )
            }
        }

        var packages: [String: PnpmLockfilePackage] = [:]
        if let packagesVal = root["packages"] {
            guard let packagesDict = packagesVal.objectDictionary else {
                throw PnpmLockfileCodecError.invalidSchema("'packages' must be a mapping.")
            }
            for (pkgKey, pkgVal) in packagesDict {
                guard let pkgObj = pkgVal.objectDictionary else {
                    throw PnpmLockfileCodecError.invalidSchema("Package '\(pkgKey)' must be a mapping.")
                }
                packages[pkgKey] = try parsePackageEntry(pkgObj, key: pkgKey)
            }
        }

        var snapshots: [String: PnpmLockfileSnapshot] = [:]
        if let snapshotsVal = root["snapshots"] {
            guard let snapshotsDict = snapshotsVal.objectDictionary else {
                throw PnpmLockfileCodecError.invalidSchema("'snapshots' must be a mapping.")
            }
            for (snapKey, snapVal) in snapshotsDict {
                guard let snapObj = snapVal.objectDictionary else {
                    throw PnpmLockfileCodecError.invalidSchema("Snapshot '\(snapKey)' must be a mapping.")
                }
                snapshots[snapKey] = try parseSnapshotEntry(snapObj, key: snapKey)
            }
        }

        return PnpmLockfileDocument(
            lockfileVersion: "9.0",
            settings: settings,
            importers: importers,
            packages: packages,
            snapshots: snapshots
        )
    }

    private static func parseImporterSection(
        _ val: PnpmYAMLValue?,
        section: String,
        importer: String
    ) throws -> [String: PnpmImporterDependency] {
        guard let val, val != .null else { return [:] }
        guard let dict = val.objectDictionary else {
            throw PnpmLockfileCodecError.invalidSchema("'\(importer).\(section)' must be a mapping.")
        }
        var out: [String: PnpmImporterDependency] = [:]
        for (depName, depVal) in dict {
            guard let depObj = depVal.objectDictionary,
                  let specifier = depObj["specifier"]?.stringValue,
                  let version = depObj["version"]?.stringValue
            else {
                throw PnpmLockfileCodecError.invalidSchema("'\(importer).\(section).\(depName)' must have 'specifier' and 'version'.")
            }
            out[depName] = PnpmImporterDependency(specifier: specifier, version: version)
        }
        return out
    }

    private static func parsePackageEntry(_ obj: [String: PnpmYAMLValue], key: String) throws -> PnpmLockfilePackage {
        var integrity: String?
        var tarball: String?
        if let resObj = obj["resolution"]?.objectDictionary {
            integrity = resObj["integrity"]?.stringValue
            tarball = resObj["tarball"]?.stringValue
        }

        func stringDict(_ field: String) -> [String: String] {
            guard let d = obj[field]?.objectDictionary else { return [:] }
            var out: [String: String] = [:]
            for (k, v) in d {
                if let s = v.stringValue {
                    out[k] = s
                }
            }
            return out
        }

        func stringList(_ field: String) -> [String] {
            guard let arr = obj[field]?.arrayValue else { return [] }
            return arr.compactMap(\.stringValue)
        }

        var peerMeta: [String: Bool] = [:]
        if let metaObj = obj["peerDependenciesMeta"]?.objectDictionary {
            for (peerName, entryVal) in metaObj {
                if let entryObj = entryVal.objectDictionary,
                   let opt = entryObj["optional"]?.boolValue
                {
                    peerMeta[peerName] = opt
                }
            }
        }

        return PnpmLockfilePackage(
            integrity: integrity,
            tarball: tarball,
            engines: stringDict("engines"),
            os: stringList("os"),
            cpu: stringList("cpu"),
            hasBin: obj["hasBin"]?.boolValue ?? false,
            peerDependencies: stringDict("peerDependencies"),
            peerDependenciesMeta: peerMeta
        )
    }

    private static func parseSnapshotEntry(_ obj: [String: PnpmYAMLValue], key: String) throws -> PnpmLockfileSnapshot {
        func stringDict(_ field: String) -> [String: String] {
            guard let d = obj[field]?.objectDictionary else { return [:] }
            var out: [String: String] = [:]
            for (k, v) in d {
                if let s = v.stringValue {
                    out[k] = s
                }
            }
            return out
        }

        let transitivePeers = obj["transitivePeerDependencies"]?.arrayValue?.compactMap(\.stringValue) ?? []
        return PnpmLockfileSnapshot(
            dependencies: stringDict("dependencies"),
            optionalDependencies: stringDict("optionalDependencies"),
            transitivePeerDependencies: transitivePeers
        )
    }

    // MARK: - Serialization

    public static func serialize(_ doc: PnpmLockfileDocument) throws -> Data {
        guard doc.lockfileVersion == "9.0" else {
            throw PnpmLockfileCodecError.unsupportedLockfileVersion(doc.lockfileVersion)
        }

        var lines: [String] = []
        lines.append("lockfileVersion: '9.0'")
        lines.append("")
        lines.append("settings:")
        lines.append("  autoInstallPeers: \(doc.settings.autoInstallPeers ? "true" : "false")")
        lines.append("  excludeLinksFromLockfile: \(doc.settings.excludeLinksFromLockfile ? "true" : "false")")

        if !doc.importers.isEmpty {
            lines.append("")
            lines.append("importers:")
            for impKey in doc.importers.keys.sorted(by: importerKeySort) {
                guard let imp = doc.importers[impKey] else { continue }
                let renderedKey = yamlScalar(impKey, forceQuoteDot: true)
                let hasAny = !imp.dependencies.isEmpty || !imp.devDependencies.isEmpty || !imp.optionalDependencies.isEmpty
                if !hasAny {
                    lines.append("  \(renderedKey): {}")
                    continue
                }
                lines.append("  \(renderedKey):")
                appendImporterSection("dependencies", imp.dependencies, to: &lines)
                appendImporterSection("devDependencies", imp.devDependencies, to: &lines)
                appendImporterSection("optionalDependencies", imp.optionalDependencies, to: &lines)
            }
        }

        if !doc.packages.isEmpty {
            lines.append("")
            lines.append("packages:")
            for pkgKey in doc.packages.keys.sorted() {
                guard let pkg = doc.packages[pkgKey] else { continue }
                lines.append("  \(yamlScalar(pkgKey)):")
                var resFields: [String] = []
                if let integrity = pkg.integrity, !integrity.isEmpty {
                    resFields.append("integrity: \(yamlScalar(integrity))")
                }
                if let tarball = pkg.tarball, !tarball.isEmpty {
                    resFields.append("tarball: \(yamlScalar(tarball))")
                }
                if !resFields.isEmpty {
                    lines.append("    resolution: {\(resFields.joined(separator: ", "))}")
                }
                if !pkg.engines.isEmpty {
                    let parts = pkg.engines.keys.sorted().map { "\(yamlScalar($0)): \(yamlScalar(pkg.engines[$0] ?? ""))" }
                    lines.append("    engines: {\(parts.joined(separator: ", "))}")
                }
                if !pkg.os.isEmpty {
                    lines.append("    os: [\(pkg.os.map { yamlScalar($0) }.joined(separator: ", "))]")
                }
                if !pkg.cpu.isEmpty {
                    lines.append("    cpu: [\(pkg.cpu.map { yamlScalar($0) }.joined(separator: ", "))]")
                }
                if pkg.hasBin {
                    lines.append("    hasBin: true")
                }
                if !pkg.peerDependencies.isEmpty {
                    lines.append("    peerDependencies:")
                    for pName in pkg.peerDependencies.keys.sorted() {
                        lines.append("      \(yamlScalar(pName)): \(yamlScalar(pkg.peerDependencies[pName] ?? ""))")
                    }
                }
                if !pkg.peerDependenciesMeta.isEmpty {
                    lines.append("    peerDependenciesMeta:")
                    for pName in pkg.peerDependenciesMeta.keys.sorted() {
                        let isOpt = pkg.peerDependenciesMeta[pName] ?? false
                        lines.append("      \(yamlScalar(pName)):")
                        lines.append("        optional: \(isOpt ? "true" : "false")")
                    }
                }
            }
        }

        if !doc.snapshots.isEmpty {
            lines.append("")
            lines.append("snapshots:")
            for snapKey in doc.snapshots.keys.sorted() {
                guard let snap = doc.snapshots[snapKey] else { continue }
                let isEmpty = snap.dependencies.isEmpty
                    && snap.optionalDependencies.isEmpty
                    && snap.transitivePeerDependencies.isEmpty
                if isEmpty {
                    lines.append("  \(yamlScalar(snapKey)): {}")
                    continue
                }
                lines.append("  \(yamlScalar(snapKey)):")
                if !snap.dependencies.isEmpty {
                    lines.append("    dependencies:")
                    for depName in snap.dependencies.keys.sorted() {
                        lines.append("      \(yamlScalar(depName)): \(yamlScalar(snap.dependencies[depName] ?? ""))")
                    }
                }
                if !snap.optionalDependencies.isEmpty {
                    lines.append("    optionalDependencies:")
                    for depName in snap.optionalDependencies.keys.sorted() {
                        lines.append("      \(yamlScalar(depName)): \(yamlScalar(snap.optionalDependencies[depName] ?? ""))")
                    }
                }
                if !snap.transitivePeerDependencies.isEmpty {
                    lines.append("    transitivePeerDependencies:")
                    for peer in snap.transitivePeerDependencies.sorted() {
                        lines.append("      - \(yamlScalar(peer))")
                    }
                }
            }
        }

        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    private static func appendImporterSection(
        _ title: String,
        _ map: [String: PnpmImporterDependency],
        to lines: inout [String]
    ) {
        guard !map.isEmpty else { return }
        lines.append("    \(title):")
        for depName in map.keys.sorted() {
            guard let dep = map[depName] else { continue }
            lines.append("      \(yamlScalar(depName)):")
            lines.append("        specifier: \(yamlScalar(dep.specifier))")
            lines.append("        version: \(yamlScalar(dep.version))")
        }
    }

    private static func importerKeySort(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == "." && rhs != "." { return true }
        if rhs == "." && lhs != "." { return false }
        return lhs < rhs
    }

    // MARK: - LockfileGraph Conversions

    public static func toLockfileGraph(_ doc: PnpmLockfileDocument) -> LockfileGraph {
        var importers: [String: LockfileImporter] = [:]
        for (impPath, imp) in doc.importers {
            var deps: [String: LockfileDependencySpec] = [:]
            for (name, d) in imp.dependencies {
                deps[name] = LockfileDependencySpec(name: name, specifier: d.specifier, resolvedVersion: d.version, section: .dependencies)
            }
            var devDeps: [String: LockfileDependencySpec] = [:]
            for (name, d) in imp.devDependencies {
                devDeps[name] = LockfileDependencySpec(name: name, specifier: d.specifier, resolvedVersion: d.version, section: .devDependencies)
            }
            var optDeps: [String: LockfileDependencySpec] = [:]
            for (name, d) in imp.optionalDependencies {
                optDeps[name] = LockfileDependencySpec(name: name, specifier: d.specifier, resolvedVersion: d.version, section: .optionalDependencies)
            }
            importers[impPath] = LockfileImporter(
                path: impPath,
                dependencies: deps,
                devDependencies: devDeps,
                optionalDependencies: optDeps
            )
        }

        var packages: [String: LockfilePackageEntry] = [:]
        let allSnapshotKeys = Set(doc.snapshots.keys)
        for snapKey in allSnapshotKeys.sorted() {
            let snap = doc.snapshots[snapKey] ?? PnpmLockfileSnapshot()
            let basePkgKey = basePackageKey(fromSnapshotKey: snapKey)
            let pkgMeta = doc.packages[snapKey] ?? doc.packages[basePkgKey] ?? PnpmLockfilePackage()
            let (name, version) = splitPackageKey(basePkgKey)
            packages[snapKey] = LockfilePackageEntry(
                key: snapKey,
                name: name,
                version: version,
                resolved: pkgMeta.tarball,
                integrity: pkgMeta.integrity,
                dependencies: snap.dependencies,
                optionalDependencies: snap.optionalDependencies,
                peerDependencies: pkgMeta.peerDependencies,
                peerDependenciesMeta: pkgMeta.peerDependenciesMeta,
                engines: pkgMeta.engines,
                os: pkgMeta.os,
                cpu: pkgMeta.cpu,
                hasBin: pkgMeta.hasBin,
                transitivePeerDependencies: snap.transitivePeerDependencies
            )
        }

        for (pkgKey, pkgMeta) in doc.packages where packages[pkgKey] == nil && !allSnapshotKeys.contains(where: { basePackageKey(fromSnapshotKey: $0) == pkgKey }) {
            let (name, version) = splitPackageKey(pkgKey)
            packages[pkgKey] = LockfilePackageEntry(
                key: pkgKey,
                name: name,
                version: version,
                resolved: pkgMeta.tarball,
                integrity: pkgMeta.integrity,
                peerDependencies: pkgMeta.peerDependencies,
                peerDependenciesMeta: pkgMeta.peerDependenciesMeta,
                engines: pkgMeta.engines,
                os: pkgMeta.os,
                cpu: pkgMeta.cpu,
                hasBin: pkgMeta.hasBin
            )
        }

        return LockfileGraph(
            kind: .pnpm,
            lockfileVersion: doc.lockfileVersion,
            importers: importers,
            packages: packages,
            settings: [
                "autoInstallPeers": doc.settings.autoInstallPeers,
                "excludeLinksFromLockfile": doc.settings.excludeLinksFromLockfile,
            ]
        )
    }

    public static func fromLockfileGraph(_ graph: LockfileGraph) -> PnpmLockfileDocument {
        var importers: [String: PnpmLockfileImporter] = [:]
        for (key, imp) in graph.importers {
            let impPath = key.isEmpty ? "." : key
            importers[impPath] = PnpmLockfileImporter(
                dependencies: imp.dependencies.mapValues { PnpmImporterDependency(specifier: $0.specifier, version: $0.resolvedVersion) },
                devDependencies: imp.devDependencies.mapValues { PnpmImporterDependency(specifier: $0.specifier, version: $0.resolvedVersion) },
                optionalDependencies: imp.optionalDependencies.mapValues { PnpmImporterDependency(specifier: $0.specifier, version: $0.resolvedVersion) }
            )
        }

        var packages: [String: PnpmLockfilePackage] = [:]
        var snapshots: [String: PnpmLockfileSnapshot] = [:]
        for (snapKey, entry) in graph.packages {
            let pkgKey = basePackageKey(fromSnapshotKey: snapKey)
            if packages[pkgKey] == nil {
                packages[pkgKey] = PnpmLockfilePackage(
                    integrity: entry.integrity,
                    tarball: entry.resolved,
                    engines: entry.engines,
                    os: entry.os,
                    cpu: entry.cpu,
                    hasBin: entry.hasBin,
                    peerDependencies: entry.peerDependencies,
                    peerDependenciesMeta: entry.peerDependenciesMeta
                )
            }
            snapshots[snapKey] = PnpmLockfileSnapshot(
                dependencies: entry.dependencies,
                optionalDependencies: entry.optionalDependencies,
                transitivePeerDependencies: entry.transitivePeerDependencies
            )
        }

        return PnpmLockfileDocument(
            lockfileVersion: "9.0",
            settings: PnpmLockfileSettings(
                autoInstallPeers: graph.settings["autoInstallPeers"] ?? true,
                excludeLinksFromLockfile: graph.settings["excludeLinksFromLockfile"] ?? true
            ),
            importers: importers,
            packages: packages,
            snapshots: snapshots
        )
    }

    // MARK: - Key & Scalar Helpers

    public static func basePackageKey(fromSnapshotKey snapshotKey: String) -> String {
        if let openParen = snapshotKey.firstIndex(of: "("), snapshotKey.hasSuffix(")") {
            return String(snapshotKey[..<openParen])
        }
        return snapshotKey
    }

    public static func splitPackageKey(_ pkgKey: String) -> (name: String, version: String) {
        let base = basePackageKey(fromSnapshotKey: pkgKey)
        let searchStart = base.hasPrefix("@") ? (base.firstIndex(of: "/") ?? base.startIndex) : base.startIndex
        if let atIdx = base[searchStart...].lastIndex(of: "@") {
            let name = String(base[..<atIdx])
            let ver = String(base[base.index(after: atIdx)...])
            return (name, ver)
        }
        return (base, "")
    }

    static func yamlScalar(_ raw: String, forceQuoteDot: Bool = false) -> String {
        if raw.isEmpty {
            return "''"
        }
        if forceQuoteDot && raw == "." {
            return "'.'"
        }
        if raw.contains("\n") || raw.contains("\r") || raw.contains("\t") || raw.contains("\0") {
            return doubleQuoteYAML(raw)
        }

        let needsQuotes: Bool = {
            if raw == "." { return true }
            if let first = raw.first,
               "@*&!%?:-{}[],#|>'\"~^<>=`".contains(first) || first.isWhitespace
            {
                return true
            }
            if let last = raw.last, last.isWhitespace {
                return true
            }
            if raw.contains(": ") || raw.contains(" #") || raw.hasSuffix(":")
                || raw.contains("(") || raw.contains(")")
                || raw.contains("^") || raw.contains("~")
                || raw.contains("*") || raw.contains(">") || raw.contains("<")
                || raw.contains("=") || raw.contains(" ")
                || raw.contains(",") || raw.contains("[") || raw.contains("]")
                || raw.contains("{") || raw.contains("}")
            {
                return true
            }
            let lower = raw.lowercased()
            if ["true", "false", "null", "~", "yes", "no", "on", "off"].contains(lower) {
                return true
            }
            if Double(raw) != nil {
                return true
            }
            return false
        }()

        if !needsQuotes {
            return raw
        }
        let escaped = raw.replacingOccurrences(of: "'", with: "''")
        return "'\(escaped)'"
    }

    private static func doubleQuoteYAML(_ raw: String) -> String {
        var out = "\""
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x00..<0x20:
                let hex = String(scalar.value, radix: 16, uppercase: false)
                out += "\\u" + String(repeating: "0", count: max(0, 4 - hex.count)) + hex
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
        return out
    }

    // MARK: - Pure-Swift YAML Parser

    private struct YAMLLine {
        let number: Int
        let indent: Int
        let content: String
    }

    static func parseYAML(_ text: String) throws -> PnpmYAMLValue {
        let rawLines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var parsedLines: [YAMLLine] = []

        for (idx, rawLine) in rawLines.enumerated() {
            let lineNum = idx + 1
            var line = rawLine
            if line.hasSuffix("\r") {
                line.removeLast()
            }
            if line.contains("\t") {
                let leadingTabs = line.prefix { $0 == "\t" || $0 == " " }
                if leadingTabs.contains("\t") {
                    throw PnpmLockfileCodecError.invalidYAML(line: lineNum, reason: "Tab indentation is not allowed in YAML.")
                }
            }

            let stripped = stripYAMLComment(line)
            let trimmed = stripped.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "---" || trimmed == "..." {
                continue
            }

            let indent = stripped.prefix(while: { $0 == " " }).count
            parsedLines.append(YAMLLine(number: lineNum, indent: indent, content: String(stripped.dropFirst(indent))))
        }

        guard !parsedLines.isEmpty else {
            return .object([])
        }

        var cursor = 0
        let result = try parseYAMLBlock(lines: parsedLines, cursor: &cursor, minIndent: parsedLines[0].indent)
        return result
    }

    private static func parseYAMLBlock(
        lines: [YAMLLine],
        cursor: inout Int,
        minIndent: Int
    ) throws -> PnpmYAMLValue {
        guard cursor < lines.count else { return .null }
        let startLine = lines[cursor]
        if startLine.content == "-" || startLine.content.hasPrefix("- ") {
            return try parseYAMLSequence(lines: lines, cursor: &cursor, indent: startLine.indent)
        }
        return try parseYAMLMapping(lines: lines, cursor: &cursor, indent: startLine.indent)
    }

    private static func parseYAMLSequence(
        lines: [YAMLLine],
        cursor: inout Int,
        indent: Int
    ) throws -> PnpmYAMLValue {
        var items: [PnpmYAMLValue] = []

        while cursor < lines.count {
            let line = lines[cursor]
            if line.indent < indent {
                break
            }
            if line.indent > indent {
                throw PnpmLockfileCodecError.invalidYAML(line: line.number, reason: "Unexpected indentation in sequence.")
            }
            guard line.content == "-" || line.content.hasPrefix("- ") else {
                break
            }

            let afterDash = line.content == "-" ? "" : String(line.content.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            cursor += 1

            if afterDash.isEmpty {
                if cursor < lines.count && lines[cursor].indent > indent {
                    let nested = try parseYAMLBlock(lines: lines, cursor: &cursor, minIndent: lines[cursor].indent)
                    items.append(nested)
                } else {
                    items.append(.null)
                }
            } else {
                try rejectUnsupportedAnchorOrAlias(afterDash, line: line.number)
                if let colonIdx = findMappingColon(in: afterDash) {
                    let keyPart = String(afterDash[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                    let valPart = String(afterDash[afterDash.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                    let key = try decodeYAMLScalarString(keyPart, line: line.number)
                    let firstVal: PnpmYAMLValue
                    if valPart.isEmpty {
                        if cursor < lines.count && lines[cursor].indent > indent + 2 {
                            firstVal = try parseYAMLBlock(lines: lines, cursor: &cursor, minIndent: lines[cursor].indent)
                        } else {
                            firstVal = .null
                        }
                    } else {
                        firstVal = try parseInlineYAMLValue(valPart, line: line.number)
                    }
                    var pairs: [(String, PnpmYAMLValue)] = [(key, firstVal)]
                    if cursor < lines.count && lines[cursor].indent > indent {
                        if case let .object(morePairs) = try parseYAMLMapping(lines: lines, cursor: &cursor, indent: lines[cursor].indent) {
                            pairs.append(contentsOf: morePairs)
                        }
                    }
                    items.append(.object(pairs))
                } else {
                    items.append(try parseInlineYAMLValue(afterDash, line: line.number))
                }
            }
        }

        return .array(items)
    }

    private static func parseYAMLMapping(
        lines: [YAMLLine],
        cursor: inout Int,
        indent: Int
    ) throws -> PnpmYAMLValue {
        var pairs: [(String, PnpmYAMLValue)] = []

        while cursor < lines.count {
            let line = lines[cursor]
            if line.indent < indent {
                break
            }
            if line.indent > indent {
                throw PnpmLockfileCodecError.invalidYAML(line: line.number, reason: "Unexpected indentation '\(line.content)'.")
            }
            if line.content == "-" || line.content.hasPrefix("- ") {
                break
            }

            try rejectUnsupportedAnchorOrAlias(line.content, line: line.number)

            guard let colonIdx = findMappingColon(in: line.content) else {
                throw PnpmLockfileCodecError.invalidYAML(line: line.number, reason: "Expected key-value mapping at '\(line.content)'.")
            }

            let rawKey = String(line.content[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let rawVal = String(line.content[line.content.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)

            if rawKey == "<<" {
                throw PnpmLockfileCodecError.unsupportedYAMLFeature(line: line.number, reason: "YAML merge keys ('<<:') are not supported.")
            }

            let key = try decodeYAMLScalarString(rawKey, line: line.number)
            cursor += 1

            if rawVal.isEmpty {
                if cursor < lines.count && lines[cursor].indent > indent {
                    let child = try parseYAMLBlock(lines: lines, cursor: &cursor, minIndent: lines[cursor].indent)
                    pairs.append((key, child))
                } else {
                    pairs.append((key, .object([])))
                }
            } else {
                try rejectUnsupportedAnchorOrAlias(rawVal, line: line.number)
                let val = try parseInlineYAMLValue(rawVal, line: line.number)
                pairs.append((key, val))
            }
        }

        return .object(pairs)
    }

    private static func parseInlineYAMLValue(_ raw: String, line: Int) throws -> PnpmYAMLValue {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        try rejectUnsupportedAnchorOrAlias(trimmed, line: line)

        if trimmed.hasPrefix("{") {
            return try parseFlowMapping(trimmed, line: line)
        }
        if trimmed.hasPrefix("[") {
            return try parseFlowSequence(trimmed, line: line)
        }
        if trimmed.hasPrefix("'") || trimmed.hasPrefix("\"") {
            return .string(try decodeYAMLScalarString(trimmed, line: line))
        }

        let lower = trimmed.lowercased()
        if lower == "null" || lower == "~" {
            return .null
        }
        if lower == "true" {
            return .bool(true)
        }
        if lower == "false" {
            return .bool(false)
        }
        return .string(trimmed)
    }

    private static func parseFlowMapping(_ raw: String, line: Int) throws -> PnpmYAMLValue {
        guard raw.hasPrefix("{") && raw.hasSuffix("}") else {
            throw PnpmLockfileCodecError.invalidYAML(line: line, reason: "Unterminated flow mapping '\(raw)'.")
        }
        let inner = String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        if inner.isEmpty {
            return .object([])
        }
        let entries = try splitFlowElements(inner, line: line)
        var pairs: [(String, PnpmYAMLValue)] = []
        for entry in entries {
            guard let colonIdx = findMappingColon(in: entry) else {
                throw PnpmLockfileCodecError.invalidYAML(line: line, reason: "Invalid flow mapping entry '\(entry)'.")
            }
            let kRaw = String(entry[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let vRaw = String(entry[entry.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            let key = try decodeYAMLScalarString(kRaw, line: line)
            let val = try parseInlineYAMLValue(vRaw, line: line)
            pairs.append((key, val))
        }
        return .object(pairs)
    }

    private static func parseFlowSequence(_ raw: String, line: Int) throws -> PnpmYAMLValue {
        guard raw.hasPrefix("[") && raw.hasSuffix("]") else {
            throw PnpmLockfileCodecError.invalidYAML(line: line, reason: "Unterminated flow sequence '\(raw)'.")
        }
        let inner = String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        if inner.isEmpty {
            return .array([])
        }
        let entries = try splitFlowElements(inner, line: line)
        let values = try entries.map { try parseInlineYAMLValue($0, line: line) }
        return .array(values)
    }

    private static func splitFlowElements(_ raw: String, line: Int) throws -> [String] {
        var result: [String] = []
        var current = ""
        var braceDepth = 0
        var bracketDepth = 0
        var inSingle = false
        var inDouble = false
        var escaped = false

        for ch in raw {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if inDouble && ch == "\\" {
                current.append(ch)
                escaped = true
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                current.append(ch)
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                current.append(ch)
                continue
            }
            if !inSingle && !inDouble {
                if ch == "{" { braceDepth += 1 }
                else if ch == "}" { braceDepth -= 1 }
                else if ch == "[" { bracketDepth += 1 }
                else if ch == "]" { bracketDepth -= 1 }
                else if ch == "," && braceDepth == 0 && bracketDepth == 0 {
                    let trimmed = current.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty {
                        result.append(trimmed)
                    }
                    current = ""
                    continue
                }
            }
            current.append(ch)
        }
        if inSingle || inDouble || braceDepth != 0 || bracketDepth != 0 {
            throw PnpmLockfileCodecError.invalidYAML(line: line, reason: "Unbalanced delimiters in flow collection.")
        }
        let tail = current.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty {
            result.append(tail)
        }
        return result
    }

    private static func decodeYAMLScalarString(_ raw: String, line: Int) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        try rejectUnsupportedAnchorOrAlias(trimmed, line: line)

        if trimmed.hasPrefix("'") {
            guard trimmed.count >= 2 && trimmed.hasSuffix("'") else {
                throw PnpmLockfileCodecError.invalidYAML(line: line, reason: "Unterminated single-quoted scalar.")
            }
            let inner = String(trimmed.dropFirst().dropLast())
            return inner.replacingOccurrences(of: "''", with: "'")
        }

        if trimmed.hasPrefix("\"") {
            guard trimmed.count >= 2 && trimmed.hasSuffix("\"") else {
                throw PnpmLockfileCodecError.invalidYAML(line: line, reason: "Unterminated double-quoted scalar.")
            }
            let inner = String(trimmed.dropFirst().dropLast())
            var out = ""
            var i = inner.startIndex
            while i < inner.endIndex {
                let ch = inner[i]
                if ch == "\\" {
                    let next = inner.index(after: i)
                    guard next < inner.endIndex else {
                        throw PnpmLockfileCodecError.invalidYAML(line: line, reason: "Trailing backslash in double-quoted string.")
                    }
                    let esc = inner[next]
                    switch esc {
                    case "\"": out.append("\"")
                    case "\\": out.append("\\")
                    case "n": out.append("\n")
                    case "r": out.append("\r")
                    case "t": out.append("\t")
                    case "/": out.append("/")
                    case "0": out.append("\0")
                    case "u":
                        let hexStart = inner.index(after: next)
                        guard let hexEnd = inner.index(hexStart, offsetBy: 4, limitedBy: inner.endIndex),
                              let code = UInt32(inner[hexStart..<hexEnd], radix: 16),
                              let scalar = UnicodeScalar(code)
                        else {
                            throw PnpmLockfileCodecError.invalidYAML(line: line, reason: "Invalid \\u escape sequence.")
                        }
                        out.unicodeScalars.append(scalar)
                        i = hexEnd
                        continue
                    default:
                        out.append(esc)
                    }
                    i = inner.index(after: next)
                } else {
                    out.append(ch)
                    i = inner.index(after: i)
                }
            }
            return out
        }

        return trimmed
    }

    private static func findMappingColon(in text: String) -> String.Index? {
        var inSingle = false
        var inDouble = false
        var escaped = false
        var braceDepth = 0
        var bracketDepth = 0

        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if escaped {
                escaped = false
                idx = text.index(after: idx)
                continue
            }
            if inDouble && ch == "\\" {
                escaped = true
                idx = text.index(after: idx)
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if !inSingle && !inDouble {
                if ch == "{" { braceDepth += 1 }
                else if ch == "}" { braceDepth -= 1 }
                else if ch == "[" { bracketDepth += 1 }
                else if ch == "]" { bracketDepth -= 1 }
                else if ch == ":" && braceDepth == 0 && bracketDepth == 0 {
                    let next = text.index(after: idx)
                    if next == text.endIndex || text[next].isWhitespace {
                        return idx
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private static func stripYAMLComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        var escaped = false

        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            if escaped {
                escaped = false
                idx = line.index(after: idx)
                continue
            }
            if inDouble && ch == "\\" {
                escaped = true
                idx = line.index(after: idx)
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if !inSingle && !inDouble && ch == "#" {
                if idx == line.startIndex || line[line.index(before: idx)].isWhitespace {
                    return String(line[..<idx])
                }
            }
            idx = line.index(after: idx)
        }
        return line
    }

    private static func rejectUnsupportedAnchorOrAlias(_ token: String, line: Int) throws {
        let trimmed = token.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        if trimmed.hasPrefix("'") || trimmed.hasPrefix("\"") {
            return
        }
        if trimmed.hasPrefix("&") {
            throw PnpmLockfileCodecError.unsupportedYAMLFeature(
                line: line,
                reason: "YAML anchors ('&') are not supported in pnpm-lock.yaml."
            )
        }
        if trimmed.hasPrefix("*") && trimmed.count > 1 {
            throw PnpmLockfileCodecError.unsupportedYAMLFeature(
                line: line,
                reason: "YAML aliases ('*') are not supported in pnpm-lock.yaml."
            )
        }
    }
}
