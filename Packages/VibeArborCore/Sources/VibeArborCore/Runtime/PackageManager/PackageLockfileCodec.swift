import Foundation

/// Dependency section inside an importer manifest or lockfile.
public enum LockfileDependencySection: String, Sendable, Equatable, Codable {
    case dependencies
    case devDependencies
    case optionalDependencies
    case peerDependencies
}

/// Resolved dependency entry for an importer in a normalized lockfile graph.
public struct LockfileDependencySpec: Sendable, Equatable, Codable {
    public var name: String
    public var specifier: String
    public var resolvedVersion: String
    public var section: LockfileDependencySection

    public init(
        name: String,
        specifier: String,
        resolvedVersion: String,
        section: LockfileDependencySection = .dependencies
    ) {
        self.name = name
        self.specifier = specifier
        self.resolvedVersion = resolvedVersion
        self.section = section
    }
}

/// Workspace or root project importer in a normalized lockfile graph.
public struct LockfileImporter: Sendable, Equatable, Codable {
    public var path: String
    public var name: String?
    public var version: String?
    public var dependencies: [String: LockfileDependencySpec]
    public var devDependencies: [String: LockfileDependencySpec]
    public var optionalDependencies: [String: LockfileDependencySpec]
    public var peerDependencies: [String: LockfileDependencySpec]
    public var engines: [String: String]
    public var os: [String]
    public var cpu: [String]
    public var license: String?

    public init(
        path: String,
        name: String? = nil,
        version: String? = nil,
        dependencies: [String: LockfileDependencySpec] = [:],
        devDependencies: [String: LockfileDependencySpec] = [:],
        optionalDependencies: [String: LockfileDependencySpec] = [:],
        peerDependencies: [String: LockfileDependencySpec] = [:],
        engines: [String: String] = [:],
        os: [String] = [],
        cpu: [String] = [],
        license: String? = nil
    ) {
        self.path = path
        self.name = name
        self.version = version
        self.dependencies = dependencies
        self.devDependencies = devDependencies
        self.optionalDependencies = optionalDependencies
        self.peerDependencies = peerDependencies
        self.engines = engines
        self.os = os
        self.cpu = cpu
        self.license = license
    }
}

/// Normalized package entry in a lockfile graph (`package-lock.json` v3 or `pnpm-lock.yaml` v9.0).
public struct LockfilePackageEntry: Sendable, Equatable, Codable {
    public var key: String
    public var name: String
    public var version: String
    public var resolved: String?
    public var integrity: String?
    public var isDev: Bool
    public var isOptional: Bool
    public var isPeer: Bool
    public var isDevOptional: Bool
    public var isLink: Bool
    public var dependencies: [String: String]
    public var optionalDependencies: [String: String]
    public var peerDependencies: [String: String]
    public var peerDependenciesMeta: [String: Bool]
    public var bin: [String: String]
    public var engines: [String: String]
    public var os: [String]
    public var cpu: [String]
    public var license: String?
    public var hasBin: Bool
    public var transitivePeerDependencies: [String]

    public init(
        key: String,
        name: String,
        version: String,
        resolved: String? = nil,
        integrity: String? = nil,
        isDev: Bool = false,
        isOptional: Bool = false,
        isPeer: Bool = false,
        isDevOptional: Bool = false,
        isLink: Bool = false,
        dependencies: [String: String] = [:],
        optionalDependencies: [String: String] = [:],
        peerDependencies: [String: String] = [:],
        peerDependenciesMeta: [String: Bool] = [:],
        bin: [String: String] = [:],
        engines: [String: String] = [:],
        os: [String] = [],
        cpu: [String] = [],
        license: String? = nil,
        hasBin: Bool = false,
        transitivePeerDependencies: [String] = []
    ) {
        self.key = key
        self.name = name
        self.version = version
        self.resolved = resolved
        self.integrity = integrity
        self.isDev = isDev
        self.isOptional = isOptional
        self.isPeer = isPeer
        self.isDevOptional = isDevOptional
        self.isLink = isLink
        self.dependencies = dependencies
        self.optionalDependencies = optionalDependencies
        self.peerDependencies = peerDependencies
        self.peerDependenciesMeta = peerDependenciesMeta
        self.bin = bin
        self.engines = engines
        self.os = os
        self.cpu = cpu
        self.license = license
        self.hasBin = hasBin
        self.transitivePeerDependencies = transitivePeerDependencies
    }
}

/// Shared cross-PM representation of a parsed lockfile dependency graph.
public struct LockfileGraph: Sendable, Equatable, Codable {
    public var kind: PackageManagerKind
    public var lockfileVersion: String
    public var name: String?
    public var version: String?
    public var importers: [String: LockfileImporter]
    public var packages: [String: LockfilePackageEntry]
    public var settings: [String: Bool]

    public init(
        kind: PackageManagerKind,
        lockfileVersion: String,
        name: String? = nil,
        version: String? = nil,
        importers: [String: LockfileImporter] = [:],
        packages: [String: LockfilePackageEntry] = [:],
        settings: [String: Bool] = [:]
    ) {
        self.kind = kind
        self.lockfileVersion = lockfileVersion
        self.name = name
        self.version = version
        self.importers = importers
        self.packages = packages
        self.settings = settings
    }
}

/// Common lockfile codec abstraction implemented by `NpmLockfileCodec` and `PnpmLockfileCodec`.
public protocol PackageLockfileCodec: Sendable {
    var kind: PackageManagerKind { get }
    var filename: String { get }
    func read(from url: URL) throws -> LockfileGraph
    func write(_ graph: LockfileGraph, to url: URL) throws
}
