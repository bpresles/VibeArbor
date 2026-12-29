import Foundation
import VibeArborContracts

/// Recursive JSON value representation used to preserve non-registry `bun.lock` entries verbatim
/// and serialize deterministic compact JSON tuples.
public enum BunLockJSONValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([BunLockJSONValue])
    case object([String: BunLockJSONValue])

    public init?(any raw: Any) {
        if raw is NSNull {
            self = .null
            return
        }
        if let str = raw as? String {
            self = .string(str)
            return
        }
        if let arr = raw as? [Any] {
            var parsed: [BunLockJSONValue] = []
            parsed.reserveCapacity(arr.count)
            for element in arr {
                guard let converted = BunLockJSONValue(any: element) else { return nil }
                parsed.append(converted)
            }
            self = .array(parsed)
            return
        }
        if let dict = raw as? [String: Any] {
            var parsed: [String: BunLockJSONValue] = [:]
            parsed.reserveCapacity(dict.count)
            for (k, v) in dict {
                guard let converted = BunLockJSONValue(any: v) else { return nil }
                parsed[k] = converted
            }
            self = .object(parsed)
            return
        }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
                return
            }
            let objCType = String(cString: number.objCType)
            let isFloatingType = objCType == "f" || objCType == "d"
            let dbl = number.doubleValue
            if !isFloatingType, dbl.isFinite, dbl >= Double(Int.min), dbl <= Double(Int.max), floor(dbl) == dbl {
                self = .int(number.intValue)
            } else {
                self = .double(dbl)
            }
            return
        }
        if let boolVal = raw as? Bool {
            self = .bool(boolVal)
            return
        }
        if let intVal = raw as? Int {
            self = .int(intVal)
            return
        }
        if let dblVal = raw as? Double {
            self = .double(dblVal)
            return
        }
        return nil
    }

    public var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        if case let .int(value) = self { return value }
        return nil
    }

    public var arrayValue: [BunLockJSONValue]? {
        if case let .array(value) = self { return value }
        return nil
    }

    public var objectValue: [String: BunLockJSONValue]? {
        if case let .object(value) = self { return value }
        return nil
    }

    public func encodedCompactJSON() -> String {
        switch self {
        case .null:
            return "null"
        case let .bool(value):
            return value ? "true" : "false"
        case let .int(value):
            return String(value)
        case let .double(value):
            if value.isFinite {
                return String(value)
            }
            return "null"
        case let .string(value):
            return Self.encodeJSONString(value)
        case let .array(items):
            let body = items.map { $0.encodedCompactJSON() }.joined(separator: ", ")
            return "[\(body)]"
        case let .object(dict):
            let entries = dict.keys.sorted().map { key in
                "\(Self.encodeJSONString(key)): \(dict[key]!.encodedCompactJSON())"
            }
            return "{\(entries.joined(separator: ", "))}"
        }
    }

    public static func encodeJSONString(_ raw: String) -> String {
        var out = "\""
        out.reserveCapacity(raw.count + 2)
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0x22:
                out += "\\\""
            case 0x5C:
                out += "\\\\"
            case 0x08:
                out += "\\b"
            case 0x0C:
                out += "\\f"
            case 0x0A:
                out += "\\n"
            case 0x0D:
                out += "\\r"
            case 0x09:
                out += "\\t"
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
}

/// Workspace entry inside the `"workspaces"` section of a standard `bun.lock`.
public struct BunLockfileWorkspace: Sendable, Equatable {
    public let name: String?
    public let version: String?
    public let dependencies: [String: String]
    public let devDependencies: [String: String]
    public let optionalDependencies: [String: String]
    public let peerDependencies: [String: String]

    public init(
        name: String? = nil,
        version: String? = nil,
        dependencies: [String: String] = [:],
        devDependencies: [String: String] = [:],
        optionalDependencies: [String: String] = [:],
        peerDependencies: [String: String] = [:]
    ) {
        self.name = name
        self.version = version
        self.dependencies = dependencies
        self.devDependencies = devDependencies
        self.optionalDependencies = optionalDependencies
        self.peerDependencies = peerDependencies
    }

    public func matchesDeclaredDependencies(of other: BunLockfileWorkspace) -> Bool {
        dependencies == other.dependencies
            && devDependencies == other.devDependencies
            && optionalDependencies == other.optionalDependencies
            && peerDependencies == other.peerDependencies
    }

    fileprivate func toJSONValue() -> BunLockJSONValue {
        var obj: [String: BunLockJSONValue] = [:]
        if let name, !name.isEmpty {
            obj["name"] = .string(name)
        }
        if let version, !version.isEmpty {
            obj["version"] = .string(version)
        }
        if !dependencies.isEmpty {
            obj["dependencies"] = .object(dependencies.mapValues { .string($0) })
        }
        if !devDependencies.isEmpty {
            obj["devDependencies"] = .object(devDependencies.mapValues { .string($0) })
        }
        if !optionalDependencies.isEmpty {
            obj["optionalDependencies"] = .object(optionalDependencies.mapValues { .string($0) })
        }
        if !peerDependencies.isEmpty {
            obj["peerDependencies"] = .object(peerDependencies.mapValues { .string($0) })
        }
        return .object(obj)
    }
}

/// Metadata object (element 2) inside a standard `bun.lock` 4-tuple registry package entry.
public struct BunLockfilePackageMetadata: Sendable, Equatable {
    public let dependencies: [String: String]
    public let optionalDependencies: [String: String]
    public let peerDependencies: [String: String]
    public let optionalPeers: [String]
    public let bin: [String: String]
    public let os: [String]
    public let cpu: [String]

    public init(
        dependencies: [String: String] = [:],
        optionalDependencies: [String: String] = [:],
        peerDependencies: [String: String] = [:],
        optionalPeers: [String] = [],
        bin: [String: String] = [:],
        os: [String] = [],
        cpu: [String] = []
    ) {
        self.dependencies = dependencies
        self.optionalDependencies = optionalDependencies
        self.peerDependencies = peerDependencies
        self.optionalPeers = optionalPeers
        self.bin = bin
        self.os = os
        self.cpu = cpu
    }

    fileprivate func toJSONObject() -> [String: BunLockJSONValue] {
        var obj: [String: BunLockJSONValue] = [:]
        if !dependencies.isEmpty {
            obj["dependencies"] = .object(dependencies.mapValues { .string($0) })
        }
        if !optionalDependencies.isEmpty {
            obj["optionalDependencies"] = .object(optionalDependencies.mapValues { .string($0) })
        }
        if !peerDependencies.isEmpty {
            obj["peerDependencies"] = .object(peerDependencies.mapValues { .string($0) })
        }
        if !optionalPeers.isEmpty {
            obj["optionalPeers"] = .array(optionalPeers.sorted().map { .string($0) })
        }
        if !bin.isEmpty {
            obj["bin"] = .object(bin.mapValues { .string($0) })
        }
        if !os.isEmpty {
            obj["os"] = os.count == 1 ? .string(os[0]) : .array(os.map { .string($0) })
        }
        if !cpu.isEmpty {
            obj["cpu"] = cpu.count == 1 ? .string(cpu[0]) : .array(cpu.map { .string($0) })
        }
        return obj
    }
}

/// Package entry tuple inside the `"packages"` map of a `bun.lock` file.
public enum BunLockfilePackageEntry: Sendable, Equatable {
    case workspace(identifier: String)
    case registry(
        identifier: String,
        registry: String,
        metadata: BunLockfilePackageMetadata,
        integrity: String
    )
    case preserved([BunLockJSONValue])

    public var identifier: String? {
        switch self {
        case let .workspace(identifier):
            return identifier
        case let .registry(identifier, _, _, _):
            return identifier
        case let .preserved(values):
            return values.first?.stringValue
        }
    }

    public var isWorkspace: Bool {
        switch self {
        case .workspace:
            return true
        case .registry:
            return false
        case let .preserved(values):
            return values.first?.stringValue?.contains("@workspace:") == true
        }
    }

    public var workspaceRelativePath: String? {
        guard isWorkspace, let id = identifier, let range = id.range(of: "@workspace:") else {
            return nil
        }
        return String(id[range.upperBound...])
    }

    public var parsedNameAndVersion: (name: String, version: SemverVersion)? {
        guard !isWorkspace, let id = identifier else { return nil }
        return NpmInstaller.splitPackageAtVersion(id)
    }

    public var integrity: String? {
        switch self {
        case .workspace:
            return nil
        case let .registry(_, _, _, integrity):
            return integrity
        case let .preserved(values):
            return values.count >= 4 ? values[3].stringValue : nil
        }
    }

    public var metadata: BunLockfilePackageMetadata? {
        switch self {
        case .workspace:
            return nil
        case let .registry(_, _, metadata, _):
            return metadata
        case let .preserved(values):
            guard values.count >= 3, let obj = values[2].objectValue else { return nil }
            return BunLockfileCodec.parsePackageMetadata(obj, packageIdentifier: values.first?.stringValue)
        }
    }

    fileprivate func toJSONArray() -> BunLockJSONValue {
        switch self {
        case let .workspace(identifier):
            return .array([.string(identifier)])
        case let .registry(identifier, _, metadata, integrity):
            // Never serialize registry URLs/credentials into bun.lock; Bun expects `""` for default npm.
            return .array([
                .string(identifier),
                .string(""),
                .object(metadata.toJSONObject()),
                .string(integrity),
            ])
        case let .preserved(values):
            return .array(values)
        }
    }
}

/// Parsed representation of a standard Bun text lockfile (`bun.lock`).
public struct BunLockfileDocument: Sendable, Equatable {
    public let lockfileVersion: Int
    public let configVersion: Int?
    public let workspaces: [String: BunLockfileWorkspace]
    public let packages: [String: BunLockfilePackageEntry]
    public let hasWorkspacesSection: Bool

    public init(
        lockfileVersion: Int = 1,
        configVersion: Int? = nil,
        workspaces: [String: BunLockfileWorkspace] = [:],
        packages: [String: BunLockfilePackageEntry] = [:],
        hasWorkspacesSection: Bool = true
    ) {
        self.lockfileVersion = lockfileVersion
        self.configVersion = configVersion
        self.workspaces = workspaces
        self.packages = packages
        self.hasWorkspacesSection = hasWorkspacesSection
    }

    public var pinsByPackage: [String: [SemverVersion]] {
        var pins: [String: [SemverVersion]] = [:]
        for entry in packages.values {
            guard let (name, version) = entry.parsedNameAndVersion else { continue }
            if !(pins[name]?.contains(version) ?? false) {
                pins[name, default: []].append(version)
            }
        }
        return pins
    }

    public func workspacePathByName() -> [String: String] {
        var map: [String: String] = [:]
        for (relPath, ws) in workspaces where !relPath.isEmpty {
            if let name = ws.name, !name.isEmpty {
                map[name] = relPath
            }
        }
        for entry in packages.values where entry.isWorkspace {
            guard let id = entry.identifier,
                  let range = id.range(of: "@workspace:")
            else {
                continue
            }
            let wsName = String(id[..<range.lowerBound])
            let relPath = String(id[range.upperBound...])
            if !wsName.isEmpty && !relPath.isEmpty {
                map[wsName] = relPath
            }
        }
        return map
    }

    public func installRelativePaths() -> Set<String> {
        let wsByName = workspacePathByName()
        var paths = Set<String>()
        for (key, entry) in packages where !entry.isWorkspace {
            if let relPath = BunLockfileCodec.installRelativePath(forLockfileKey: key, workspacePathByName: wsByName) {
                paths.insert(relPath)
            }
        }
        return paths
    }
}

public enum BunLockfileCodecError: Error, LocalizedError, Sendable, Equatable {
    case invalidUTF8
    case invalidJSON(String)
    case invalidSchema(String)

    public var errorDescription: String? {
        switch self {
        case .invalidUTF8:
            return "bun.lock is not valid UTF-8 text."
        case let .invalidJSON(detail):
            return "bun.lock contains invalid JSON/JSONC: \(detail)"
        case let .invalidSchema(detail):
            return "bun.lock has an invalid structure: \(detail)"
        }
    }
}

/// Parser, serializer, key mapper, and freshness checker for standard `bun.lock` files.
public enum BunLockfileCodec: Sendable {
    public static func parse(data: Data) throws -> BunLockfileDocument {
        guard let rawText = String(data: data, encoding: .utf8) else {
            throw BunLockfileCodecError.invalidUTF8
        }

        let cleanText = NpmInstaller.stripJSONC(rawText)
        guard let cleanData = cleanText.data(using: .utf8) else {
            throw BunLockfileCodecError.invalidUTF8
        }

        let parsedObject: Any
        do {
            parsedObject = try JSONSerialization.jsonObject(with: cleanData, options: [])
        } catch {
            throw BunLockfileCodecError.invalidJSON(error.localizedDescription)
        }

        guard let rootDict = parsedObject as? [String: Any] else {
            throw BunLockfileCodecError.invalidSchema("Root value must be a JSON object.")
        }

        let lockfileVersion: Int
        if let rawVersion = rootDict["lockfileVersion"] {
            guard let jsonVal = BunLockJSONValue(any: rawVersion), let intVal = jsonVal.intValue else {
                throw BunLockfileCodecError.invalidSchema("'lockfileVersion' must be an integer.")
            }
            lockfileVersion = intVal
        } else {
            lockfileVersion = 1
        }

        let configVersion: Int?
        if let rawConfig = rootDict["configVersion"], !(rawConfig is NSNull) {
            guard let jsonVal = BunLockJSONValue(any: rawConfig), let intVal = jsonVal.intValue else {
                throw BunLockfileCodecError.invalidSchema("'configVersion' must be an integer.")
            }
            configVersion = intVal
        } else {
            configVersion = nil
        }

        let hasWorkspacesSection = rootDict["workspaces"] != nil
        var workspaces: [String: BunLockfileWorkspace] = [:]
        if let rawWorkspaces = rootDict["workspaces"] {
            guard let wsDict = rawWorkspaces as? [String: Any] else {
                throw BunLockfileCodecError.invalidSchema("'workspaces' must be a JSON object.")
            }
            for (wsPath, wsValue) in wsDict {
                guard let wsObj = wsValue as? [String: Any] else {
                    throw BunLockfileCodecError.invalidSchema("Workspace '\(wsPath)' must be a JSON object.")
                }
                workspaces[wsPath] = try parseWorkspace(wsObj, path: wsPath)
            }
        }

        var packages: [String: BunLockfilePackageEntry] = [:]
        if let rawPackages = rootDict["packages"] {
            guard let pkgsDict = rawPackages as? [String: Any] else {
                throw BunLockfileCodecError.invalidSchema("'packages' must be a JSON object.")
            }
            for (pkgKey, pkgValue) in pkgsDict {
                guard let rawTuple = pkgValue as? [Any],
                      let convertedTuple = BunLockJSONValue(any: rawTuple)?.arrayValue
                else {
                    throw BunLockfileCodecError.invalidSchema("Package entry '\(pkgKey)' must be a JSON array tuple.")
                }
                packages[pkgKey] = parsePackageEntry(convertedTuple)
            }
        }

        return BunLockfileDocument(
            lockfileVersion: lockfileVersion,
            configVersion: configVersion,
            workspaces: workspaces,
            packages: packages,
            hasWorkspacesSection: hasWorkspacesSection
        )
    }

    public static func parseIfValid(data: Data) -> BunLockfileDocument? {
        try? parse(data: data)
    }

    public static func serialize(_ doc: BunLockfileDocument) throws -> Data {
        var lines: [String] = ["{"]
        lines.append("  \"lockfileVersion\": \(doc.lockfileVersion),")
        if let configVersion = doc.configVersion {
            lines.append("  \"configVersion\": \(configVersion),")
        }

        if doc.workspaces.isEmpty {
            lines.append("  \"workspaces\": {},")
        } else {
            lines.append("  \"workspaces\": {")
            var sortedWorkspaceKeys: [String] = []
            if doc.workspaces[""] != nil {
                sortedWorkspaceKeys.append("")
            }
            sortedWorkspaceKeys.append(contentsOf: doc.workspaces.keys.filter { !$0.isEmpty }.sorted())

            for (idx, wsKey) in sortedWorkspaceKeys.enumerated() {
                guard let ws = doc.workspaces[wsKey] else { continue }
                let comma = idx < sortedWorkspaceKeys.count - 1 ? "," : ""
                let keyLiteral = BunLockJSONValue.encodeJSONString(wsKey)
                let wsObjLines = serializeWorkspaceBlock(ws)
                if wsObjLines.isEmpty {
                    lines.append("    \(keyLiteral): {}\(comma)")
                } else {
                    lines.append("    \(keyLiteral): {")
                    for innerLine in wsObjLines {
                        lines.append("      \(innerLine)")
                    }
                    lines.append("    }\(comma)")
                }
            }
            lines.append("  },")
        }

        if doc.packages.isEmpty {
            lines.append("  \"packages\": {}")
        } else {
            lines.append("  \"packages\": {")
            let sortedPkgKeys = doc.packages.keys.sorted()
            for (idx, pkgKey) in sortedPkgKeys.enumerated() {
                guard let entry = doc.packages[pkgKey] else { continue }
                let comma = idx < sortedPkgKeys.count - 1 ? "," : ""
                let keyLiteral = BunLockJSONValue.encodeJSONString(pkgKey)
                let tupleLiteral = entry.toJSONArray().encodedCompactJSON()
                lines.append("    \(keyLiteral): \(tupleLiteral)\(comma)")
            }
            lines.append("  }")
        }

        lines.append("}")
        let serialized = lines.joined(separator: "\n") + "\n"
        guard let data = serialized.data(using: .utf8) else {
            throw BunLockfileCodecError.invalidUTF8
        }
        return data
    }

    public static func splitPackageKeySegments(_ key: String) -> [String] {
        guard !key.isEmpty else { return [] }
        let parts = key.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var segments: [String] = []
        var index = 0
        while index < parts.count {
            let current = parts[index]
            if current.hasPrefix("@"), index + 1 < parts.count {
                segments.append("\(current)/\(parts[index + 1])")
                index += 2
            } else {
                segments.append(current)
                index += 1
            }
        }
        return segments
    }

    public static func lockfilePackageKey(
        forInstallPath installRelPath: String,
        workspaceNameByPath: [String: String]
    ) -> String {
        let sortedWorkspacePaths = workspaceNameByPath.keys
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }

        for wsPath in sortedWorkspacePaths {
            let prefix = "\(wsPath)/node_modules/"
            if installRelPath.hasPrefix(prefix),
               let wsName = workspaceNameByPath[wsPath],
               !wsName.isEmpty
            {
                let remainder = String(installRelPath.dropFirst(prefix.count))
                let segments = remainder.components(separatedBy: "/node_modules/")
                return ([wsName] + segments).joined(separator: "/")
            }
        }

        if installRelPath.hasPrefix("node_modules/") {
            let remainder = String(installRelPath.dropFirst("node_modules/".count))
            let segments = remainder.components(separatedBy: "/node_modules/")
            return segments.joined(separator: "/")
        }

        if let range = installRelPath.range(of: "/node_modules/") {
            let wsPath = String(installRelPath[..<range.lowerBound])
            let remainder = String(installRelPath[range.upperBound...])
            let segments = remainder.components(separatedBy: "/node_modules/")
            if let wsName = workspaceNameByPath[wsPath], !wsName.isEmpty {
                return ([wsName] + segments).joined(separator: "/")
            }
            return segments.joined(separator: "/")
        }

        return installRelPath
    }

    public static func installRelativePath(
        forLockfileKey key: String,
        workspacePathByName: [String: String]
    ) -> String? {
        guard !key.isEmpty,
              !key.contains("\0"),
              !key.contains("\\"),
              !key.hasPrefix("/"),
              !key.hasSuffix("/"),
              !key.contains("//")
        else {
            return nil
        }

        let segments = splitPackageKeySegments(key)
        guard !segments.isEmpty else { return nil }
        for segment in segments {
            guard NpmInstaller.isSafePackageName(segment) else {
                return nil
            }
        }

        if segments.count >= 2, let wsRel = workspacePathByName[segments[0]] {
            guard isSafeWorkspaceRelativePath(wsRel) else {
                return nil
            }
            let suffix = segments.dropFirst().joined(separator: "/node_modules/")
            return "\(wsRel)/node_modules/\(suffix)"
        }

        return "node_modules/" + segments.joined(separator: "/node_modules/")
    }

    public static func isExistingLockfileUpToDate(
        existing: BunLockfileDocument,
        currentWorkspaces: [String: BunLockfileWorkspace],
        resolvedNonShimmedPackages: [(realName: String, version: SemverVersion)]
    ) -> Bool {
        guard existing.hasWorkspacesSection else { return false }
        guard Set(existing.workspaces.keys) == Set(currentWorkspaces.keys) else {
            return false
        }
        for (wsKey, currentWS) in currentWorkspaces {
            guard let existingWS = existing.workspaces[wsKey],
                  existingWS.matchesDeclaredDependencies(of: currentWS)
            else {
                return false
            }
        }
        let pins = existing.pinsByPackage
        for (realName, version) in resolvedNonShimmedPackages {
            guard let pinnedVersions = pins[realName], pinnedVersions.contains(version) else {
                return false
            }
        }
        return true
    }

    // MARK: - Private Helpers

    private static func isSafeWorkspaceRelativePath(_ relPath: String) -> Bool {
        guard !relPath.isEmpty,
              !relPath.contains("\0"),
              !relPath.contains("\\"),
              !relPath.hasPrefix("/"),
              !relPath.hasSuffix("/"),
              !relPath.contains("//")
        else {
            return false
        }
        let parts = relPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for part in parts {
            if part.isEmpty || part == "." || part == ".." {
                return false
            }
        }
        return true
    }

    private static func parseWorkspace(_ dict: [String: Any], path: String) throws -> BunLockfileWorkspace {
        func stringDict(_ field: String) throws -> [String: String] {
            guard let raw = dict[field], !(raw is NSNull) else { return [:] }
            guard let obj = raw as? [String: Any] else {
                throw BunLockfileCodecError.invalidSchema("Workspace '\(path)' field '\(field)' must be an object.")
            }
            var out: [String: String] = [:]
            for (k, v) in obj {
                guard let str = v as? String else {
                    throw BunLockfileCodecError.invalidSchema("Workspace '\(path)' dependency '\(k)' must be a string.")
                }
                out[k] = str
            }
            return out
        }

        let name = dict["name"] as? String
        let version = dict["version"] as? String
        return BunLockfileWorkspace(
            name: name,
            version: version,
            dependencies: try stringDict("dependencies"),
            devDependencies: try stringDict("devDependencies"),
            optionalDependencies: try stringDict("optionalDependencies"),
            peerDependencies: try stringDict("peerDependencies")
        )
    }

    private static func parsePackageEntry(_ tuple: [BunLockJSONValue]) -> BunLockfilePackageEntry {
        if tuple.count == 1, let id = tuple[0].stringValue, id.contains("@workspace:") {
            return .workspace(identifier: id)
        }
        if tuple.count == 4,
           let id = tuple[0].stringValue,
           let registry = tuple[1].stringValue,
           let metaObj = tuple[2].objectValue,
           let integrity = tuple[3].stringValue
        {
            let metadata = parsePackageMetadata(metaObj, packageIdentifier: id)
            return .registry(identifier: id, registry: registry, metadata: metadata, integrity: integrity)
        }
        return .preserved(tuple)
    }

    fileprivate static func parsePackageMetadata(
        _ obj: [String: BunLockJSONValue],
        packageIdentifier: String?
    ) -> BunLockfilePackageMetadata {
        func stringMap(_ key: String) -> [String: String] {
            guard let raw = obj[key]?.objectValue else { return [:] }
            var out: [String: String] = [:]
            for (k, v) in raw {
                if let s = v.stringValue {
                    out[k] = s
                }
            }
            return out
        }

        func stringListOrSingle(_ key: String) -> [String] {
            guard let val = obj[key] else { return [] }
            if let s = val.stringValue {
                return [s]
            }
            if let arr = val.arrayValue {
                return arr.compactMap(\.stringValue)
            }
            return []
        }

        let binMap: [String: String] = {
            guard let rawBin = obj["bin"] else { return [:] }
            if let dict = rawBin.objectValue {
                var out: [String: String] = [:]
                for (k, v) in dict {
                    if let s = v.stringValue {
                        out[k] = s
                    }
                }
                return out
            }
            if let singlePath = rawBin.stringValue {
                let defaultBinName: String
                if let id = packageIdentifier,
                   let (pkgName, _) = NpmInstaller.splitPackageAtVersion(id)
                {
                    defaultBinName = pkgName.split(separator: "/").last.map(String.init) ?? pkgName
                } else {
                    defaultBinName = "bin"
                }
                return [defaultBinName: singlePath]
            }
            return [:]
        }()

        return BunLockfilePackageMetadata(
            dependencies: stringMap("dependencies"),
            optionalDependencies: stringMap("optionalDependencies"),
            peerDependencies: stringMap("peerDependencies"),
            optionalPeers: stringListOrSingle("optionalPeers"),
            bin: binMap,
            os: stringListOrSingle("os"),
            cpu: stringListOrSingle("cpu")
        )
    }

    private static func serializeWorkspaceBlock(_ ws: BunLockfileWorkspace) -> [String] {
        var fields: [(String, String)] = []
        if let name = ws.name, !name.isEmpty {
            fields.append(("name", BunLockJSONValue.encodeJSONString(name)))
        }
        if let version = ws.version, !version.isEmpty {
            fields.append(("version", BunLockJSONValue.encodeJSONString(version)))
        }
        for (label, dict) in [
            ("dependencies", ws.dependencies),
            ("devDependencies", ws.devDependencies),
            ("optionalDependencies", ws.optionalDependencies),
            ("peerDependencies", ws.peerDependencies),
        ] where !dict.isEmpty {
            fields.append((label, serializeStringMapLines(dict)))
        }

        if fields.isEmpty {
            return []
        }

        var lines: [String] = []
        for (idx, field) in fields.enumerated() {
            let comma = idx < fields.count - 1 ? "," : ""
            lines.append("\"\(field.0)\": \(field.1)\(comma)")
        }
        return lines
    }

    private static func serializeStringMapLines(_ map: [String: String]) -> String {
        let sortedKeys = map.keys.sorted()
        if sortedKeys.isEmpty {
            return "{}"
        }
        var lines: [String] = ["{"]
        for (idx, key) in sortedKeys.enumerated() {
            let comma = idx < sortedKeys.count - 1 ? "," : ""
            let k = BunLockJSONValue.encodeJSONString(key)
            let v = BunLockJSONValue.encodeJSONString(map[key] ?? "")
            lines.append("        \(k): \(v)\(comma)")
        }
        lines.append("      }")
        return lines.joined(separator: "\n")
    }
}
