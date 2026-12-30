import Foundation

/// Errors raised when parsing or serializing a strict `package-lock.json` (lockfileVersion 3).
public enum NpmLockfileCodecError: Error, LocalizedError, Sendable, Equatable {
    case invalidJSON(String)
    case unsupportedLockfileVersion(String)
    case invalidSchema(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidJSON(reason):
            return "Malformed package-lock.json: \(reason)"
        case let .unsupportedLockfileVersion(found):
            return "Unsupported package-lock.json lockfileVersion '\(found)': expected lockfileVersion 3."
        case let .invalidSchema(reason):
            return "Invalid package-lock.json schema: \(reason)"
        }
    }
}

/// Typed representation of a single entry under `"packages"` in `package-lock.json` v3.
public struct NpmLockfilePackage: Sendable, Equatable {
    public var name: String?
    public var version: String?
    public var resolved: String?
    public var integrity: String?
    public var dev: Bool
    public var optional: Bool
    public var peer: Bool
    public var devOptional: Bool
    public var link: Bool
    public var dependencies: [String: String]
    public var devDependencies: [String: String]
    public var optionalDependencies: [String: String]
    public var peerDependencies: [String: String]
    public var peerDependenciesMeta: [String: Bool]
    public var bin: [String: String]
    public var engines: [String: String]
    public var os: [String]
    public var cpu: [String]
    public var license: String?

    public init(
        name: String? = nil,
        version: String? = nil,
        resolved: String? = nil,
        integrity: String? = nil,
        dev: Bool = false,
        optional: Bool = false,
        peer: Bool = false,
        devOptional: Bool = false,
        link: Bool = false,
        dependencies: [String: String] = [:],
        devDependencies: [String: String] = [:],
        optionalDependencies: [String: String] = [:],
        peerDependencies: [String: String] = [:],
        peerDependenciesMeta: [String: Bool] = [:],
        bin: [String: String] = [:],
        engines: [String: String] = [:],
        os: [String] = [],
        cpu: [String] = [],
        license: String? = nil
    ) {
        self.name = name
        self.version = version
        self.resolved = resolved
        self.integrity = integrity
        self.dev = dev
        self.optional = optional
        self.peer = peer
        self.devOptional = devOptional
        self.link = link
        self.dependencies = dependencies
        self.devDependencies = devDependencies
        self.optionalDependencies = optionalDependencies
        self.peerDependencies = peerDependencies
        self.peerDependenciesMeta = peerDependenciesMeta
        self.bin = bin
        self.engines = engines
        self.os = os
        self.cpu = cpu
        self.license = license
    }
}

/// Full typed `package-lock.json` v3 document.
public struct NpmLockfileDocument: Sendable, Equatable {
    public var name: String?
    public var version: String?
    public var lockfileVersion: Int
    public var requires: Bool
    public var packages: [String: NpmLockfilePackage]

    public init(
        name: String? = nil,
        version: String? = nil,
        lockfileVersion: Int = 3,
        requires: Bool = true,
        packages: [String: NpmLockfilePackage] = [:]
    ) {
        self.name = name
        self.version = version
        self.lockfileVersion = lockfileVersion
        self.requires = requires
        self.packages = packages
    }
}

/// Strict `package-lock.json` (lockfileVersion 3) codec compatible with npm 12.
public struct NpmLockfileCodec: PackageLockfileCodec, Sendable {
    public let kind: PackageManagerKind = .npm
    public let filename: String = "package-lock.json"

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

    public static func parse(data: Data) throws -> NpmLockfileDocument {
        let rawObj: Any
        do {
            rawObj = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw NpmLockfileCodecError.invalidJSON(error.localizedDescription)
        }

        guard let root = rawObj as? [String: Any] else {
            throw NpmLockfileCodecError.invalidSchema("Top-level JSON value must be an object.")
        }

        guard let rawVersion = root["lockfileVersion"] else {
            throw NpmLockfileCodecError.unsupportedLockfileVersion("missing")
        }
        guard let versionNum = rawVersion as? NSNumber,
              CFGetTypeID(versionNum) != CFBooleanGetTypeID(),
              floor(versionNum.doubleValue) == versionNum.doubleValue,
              versionNum.intValue == 3
        else {
            throw NpmLockfileCodecError.unsupportedLockfileVersion(String(describing: rawVersion))
        }

        guard let rawPackages = root["packages"] as? [String: Any] else {
            throw NpmLockfileCodecError.invalidSchema("Missing or non-object 'packages' map in lockfileVersion 3.")
        }

        var packages: [String: NpmLockfilePackage] = [:]
        packages.reserveCapacity(rawPackages.count)

        for (key, value) in rawPackages {
            guard let entryDict = value as? [String: Any] else {
                throw NpmLockfileCodecError.invalidSchema("Package entry '\(key)' must be an object.")
            }
            packages[key] = try parsePackageEntry(entryDict, key: key)
        }

        let name = root["name"] as? String
        let version = root["version"] as? String
        let requires = (root["requires"] as? Bool) ?? true

        return NpmLockfileDocument(
            name: name,
            version: version,
            lockfileVersion: 3,
            requires: requires,
            packages: packages
        )
    }

    private static func parsePackageEntry(_ dict: [String: Any], key: String) throws -> NpmLockfilePackage {
        func stringDict(_ field: String) throws -> [String: String] {
            guard let raw = dict[field], !(raw is NSNull) else { return [:] }
            guard let obj = raw as? [String: Any] else {
                throw NpmLockfileCodecError.invalidSchema("'\(key).\(field)' must be an object.")
            }
            var out: [String: String] = [:]
            for (k, v) in obj {
                guard let s = v as? String else {
                    throw NpmLockfileCodecError.invalidSchema("'\(key).\(field).\(k)' must be a string.")
                }
                out[k] = s
            }
            return out
        }

        func stringListOrSingle(_ field: String) -> [String] {
            guard let raw = dict[field] else { return [] }
            if let str = raw as? String {
                return [str]
            }
            if let arr = raw as? [Any] {
                return arr.compactMap { $0 as? String }
            }
            return []
        }

        let name = dict["name"] as? String
        let pkgNameFallback = name ?? packageName(fromInstallKey: key)

        let binMap: [String: String]
        if let binDict = dict["bin"] as? [String: Any] {
            var out: [String: String] = [:]
            for (k, v) in binDict {
                if let s = v as? String {
                    out[k] = s
                }
            }
            binMap = out
        } else if let binStr = dict["bin"] as? String {
            let shortName = pkgNameFallback.split(separator: "/").last.map(String.init) ?? pkgNameFallback
            binMap = [shortName: binStr]
        } else {
            binMap = [:]
        }

        var peerMeta: [String: Bool] = [:]
        if let rawMeta = dict["peerDependenciesMeta"] as? [String: Any] {
            for (peerPkg, rawObj) in rawMeta {
                if let obj = rawObj as? [String: Any], let opt = obj["optional"] as? Bool {
                    peerMeta[peerPkg] = opt
                }
            }
        }

        return NpmLockfilePackage(
            name: name,
            version: dict["version"] as? String,
            resolved: dict["resolved"] as? String,
            integrity: dict["integrity"] as? String,
            dev: (dict["dev"] as? Bool) ?? false,
            optional: (dict["optional"] as? Bool) ?? false,
            peer: (dict["peer"] as? Bool) ?? false,
            devOptional: (dict["devOptional"] as? Bool) ?? false,
            link: (dict["link"] as? Bool) ?? false,
            dependencies: try stringDict("dependencies"),
            devDependencies: try stringDict("devDependencies"),
            optionalDependencies: try stringDict("optionalDependencies"),
            peerDependencies: try stringDict("peerDependencies"),
            peerDependenciesMeta: peerMeta,
            bin: binMap,
            engines: try stringDict("engines"),
            os: stringListOrSingle("os"),
            cpu: stringListOrSingle("cpu"),
            license: dict["license"] as? String
        )
    }

    // MARK: - Serialization

    public static func serialize(_ document: NpmLockfileDocument) throws -> Data {
        guard document.lockfileVersion == 3 else {
            throw NpmLockfileCodecError.unsupportedLockfileVersion(String(document.lockfileVersion))
        }

        var root: [String: BunLockJSONValue] = [
            "lockfileVersion": .int(3),
            "requires": .bool(document.requires),
        ]
        if let name = document.name, !name.isEmpty {
            root["name"] = .string(name)
        }
        if let version = document.version, !version.isEmpty {
            root["version"] = .string(version)
        }

        var pkgObjects: [String: BunLockJSONValue] = [:]
        for (key, entry) in document.packages {
            pkgObjects[key] = serializePackageEntry(entry)
        }
        root["packages"] = .object(pkgObjects)

        let text = serializePrettyJSON(.object(root), indent: 0) + "\n"
        return Data(text.utf8)
    }

    private static func serializePackageEntry(_ entry: NpmLockfilePackage) -> BunLockJSONValue {
        var obj: [String: BunLockJSONValue] = [:]
        if let name = entry.name, !name.isEmpty {
            obj["name"] = .string(name)
        }
        if let version = entry.version, !version.isEmpty {
            obj["version"] = .string(version)
        }
        if let resolved = entry.resolved, !resolved.isEmpty {
            obj["resolved"] = .string(resolved)
        }
        if let integrity = entry.integrity, !integrity.isEmpty {
            obj["integrity"] = .string(integrity)
        }
        if entry.dev { obj["dev"] = .bool(true) }
        if entry.optional { obj["optional"] = .bool(true) }
        if entry.peer { obj["peer"] = .bool(true) }
        if entry.devOptional { obj["devOptional"] = .bool(true) }
        if entry.link { obj["link"] = .bool(true) }

        if !entry.dependencies.isEmpty {
            obj["dependencies"] = .object(entry.dependencies.mapValues { .string($0) })
        }
        if !entry.devDependencies.isEmpty {
            obj["devDependencies"] = .object(entry.devDependencies.mapValues { .string($0) })
        }
        if !entry.optionalDependencies.isEmpty {
            obj["optionalDependencies"] = .object(entry.optionalDependencies.mapValues { .string($0) })
        }
        if !entry.peerDependencies.isEmpty {
            obj["peerDependencies"] = .object(entry.peerDependencies.mapValues { .string($0) })
        }
        if !entry.peerDependenciesMeta.isEmpty {
            var metaObj: [String: BunLockJSONValue] = [:]
            for (pkg, isOpt) in entry.peerDependenciesMeta {
                metaObj[pkg] = .object(["optional": .bool(isOpt)])
            }
            obj["peerDependenciesMeta"] = .object(metaObj)
        }
        if !entry.bin.isEmpty {
            obj["bin"] = .object(entry.bin.mapValues { .string($0) })
        }
        if !entry.engines.isEmpty {
            obj["engines"] = .object(entry.engines.mapValues { .string($0) })
        }
        if !entry.os.isEmpty {
            obj["os"] = .array(entry.os.map { .string($0) })
        }
        if !entry.cpu.isEmpty {
            obj["cpu"] = .array(entry.cpu.map { .string($0) })
        }
        if let license = entry.license, !license.isEmpty {
            obj["license"] = .string(license)
        }

        return .object(obj)
    }

    // MARK: - LockfileGraph Conversions

    public static func toLockfileGraph(_ doc: NpmLockfileDocument) -> LockfileGraph {
        var importers: [String: LockfileImporter] = [:]
        var packages: [String: LockfilePackageEntry] = [:]

        for (key, entry) in doc.packages {
            if isImporterKey(key, entry: entry) {
                var deps: [String: LockfileDependencySpec] = [:]
                for (name, spec) in entry.dependencies {
                    deps[name] = LockfileDependencySpec(name: name, specifier: spec, resolvedVersion: "", section: .dependencies)
                }
                var devDeps: [String: LockfileDependencySpec] = [:]
                for (name, spec) in entry.devDependencies {
                    devDeps[name] = LockfileDependencySpec(name: name, specifier: spec, resolvedVersion: "", section: .devDependencies)
                }
                var optDeps: [String: LockfileDependencySpec] = [:]
                for (name, spec) in entry.optionalDependencies {
                    optDeps[name] = LockfileDependencySpec(name: name, specifier: spec, resolvedVersion: "", section: .optionalDependencies)
                }
                var peerDeps: [String: LockfileDependencySpec] = [:]
                for (name, spec) in entry.peerDependencies {
                    peerDeps[name] = LockfileDependencySpec(name: name, specifier: spec, resolvedVersion: "", section: .peerDependencies)
                }
                importers[key] = LockfileImporter(
                    path: key,
                    name: entry.name,
                    version: entry.version,
                    dependencies: deps,
                    devDependencies: devDeps,
                    optionalDependencies: optDeps,
                    peerDependencies: peerDeps,
                    engines: entry.engines,
                    os: entry.os,
                    cpu: entry.cpu,
                    license: entry.license
                )
            } else {
                let pkgName = entry.name ?? packageName(fromInstallKey: key)
                packages[key] = LockfilePackageEntry(
                    key: key,
                    name: pkgName,
                    version: entry.version ?? "",
                    resolved: entry.resolved,
                    integrity: entry.integrity,
                    isDev: entry.dev,
                    isOptional: entry.optional,
                    isPeer: entry.peer,
                    isDevOptional: entry.devOptional,
                    isLink: entry.link,
                    dependencies: entry.dependencies,
                    optionalDependencies: entry.optionalDependencies,
                    peerDependencies: entry.peerDependencies,
                    peerDependenciesMeta: entry.peerDependenciesMeta,
                    bin: entry.bin,
                    engines: entry.engines,
                    os: entry.os,
                    cpu: entry.cpu,
                    license: entry.license,
                    hasBin: !entry.bin.isEmpty
                )
            }
        }

        return LockfileGraph(
            kind: .npm,
            lockfileVersion: String(doc.lockfileVersion),
            name: doc.name,
            version: doc.version,
            importers: importers,
            packages: packages,
            settings: ["requires": doc.requires]
        )
    }

    public static func fromLockfileGraph(_ graph: LockfileGraph) -> NpmLockfileDocument {
        var pkgMap: [String: NpmLockfilePackage] = [:]

        for (importerKey, imp) in graph.importers {
            let normalizedKey = (importerKey == ".") ? "" : importerKey
            pkgMap[normalizedKey] = NpmLockfilePackage(
                name: imp.name,
                version: imp.version,
                dependencies: imp.dependencies.mapValues(\.specifier),
                devDependencies: imp.devDependencies.mapValues(\.specifier),
                optionalDependencies: imp.optionalDependencies.mapValues(\.specifier),
                peerDependencies: imp.peerDependencies.mapValues(\.specifier),
                engines: imp.engines,
                os: imp.os,
                cpu: imp.cpu,
                license: imp.license
            )
        }

        for (key, pkg) in graph.packages {
            pkgMap[key] = NpmLockfilePackage(
                name: (pkg.name != packageName(fromInstallKey: key) && !pkg.isLink) ? pkg.name : nil,
                version: pkg.version.isEmpty ? nil : pkg.version,
                resolved: pkg.resolved,
                integrity: pkg.integrity,
                dev: pkg.isDev,
                optional: pkg.isOptional,
                peer: pkg.isPeer,
                devOptional: pkg.isDevOptional,
                link: pkg.isLink,
                dependencies: pkg.dependencies,
                optionalDependencies: pkg.optionalDependencies,
                peerDependencies: pkg.peerDependencies,
                peerDependenciesMeta: pkg.peerDependenciesMeta,
                bin: pkg.bin,
                engines: pkg.engines,
                os: pkg.os,
                cpu: pkg.cpu,
                license: pkg.license
            )
        }

        return NpmLockfileDocument(
            name: graph.name,
            version: graph.version,
            lockfileVersion: 3,
            requires: graph.settings["requires"] ?? true,
            packages: pkgMap
        )
    }

    // MARK: - Helpers

    public static func packageName(fromInstallKey key: String) -> String {
        guard !key.isEmpty else { return "" }
        if key.hasPrefix("node_modules/") {
            let components = key.components(separatedBy: "/node_modules/")
            if let last = components.last, !last.isEmpty {
                return String(last.dropFirst(last.hasPrefix("node_modules/") ? "node_modules/".count : 0))
            }
        }
        let parts = key.components(separatedBy: "node_modules/")
        return parts.last ?? key
    }

    private static func isImporterKey(_ key: String, entry: NpmLockfilePackage) -> Bool {
        if entry.link { return false }
        if key == "" { return true }
        return !key.hasPrefix("node_modules/") && !key.contains("/node_modules/")
    }

    private static func serializePrettyJSON(_ value: BunLockJSONValue, indent: Int) -> String {
        let pad = String(repeating: " ", count: indent)
        let childPad = String(repeating: " ", count: indent + 2)

        switch value {
        case .null:
            return "null"
        case let .bool(v):
            return v ? "true" : "false"
        case let .int(v):
            return String(v)
        case let .double(v):
            return v.isFinite ? String(v) : "null"
        case let .string(v):
            return BunLockJSONValue.encodeJSONString(v)
        case let .array(items):
            if items.isEmpty { return "[]" }
            let rendered = items.map { childPad + serializePrettyJSON($0, indent: indent + 2) }
            return "[\n" + rendered.joined(separator: ",\n") + "\n" + pad + "]"
        case let .object(dict):
            if dict.isEmpty { return "{}" }
            let sortedKeys = dict.keys.sorted()
            let rendered = sortedKeys.map { key in
                let encodedKey = BunLockJSONValue.encodeJSONString(key)
                let encodedVal = serializePrettyJSON(dict[key]!, indent: indent + 2)
                return "\(childPad)\(encodedKey): \(encodedVal)"
            }
            return "{\n" + rendered.joined(separator: ",\n") + "\n" + pad + "}"
        }
    }
}
