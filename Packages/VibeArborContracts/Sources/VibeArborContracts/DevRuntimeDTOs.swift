import Foundation

/// Transpilation / validation mode used by `JSModuleCompiling`.
public enum JSTransformMode: String, Codable, Sendable, Equatable, CaseIterable {
    case browserESM = "browser_esm"
    case workerCJS = "worker_cjs"
    case check
    case svgr
}

/// Output produced by transforming or checking a JS/TS/JSX/SVG module.
public struct JSTransformOutput: Codable, Sendable, Equatable {
    public let exitCode: Int32
    public let code: String
    public let sourceMap: String?
    public let error: String?
    public let exportsJSON: String?

    public init(
        exitCode: Int32 = 0,
        code: String = "",
        sourceMap: String? = nil,
        error: String? = nil,
        exportsJSON: String? = nil
    ) {
        self.exitCode = exitCode
        self.code = code
        self.sourceMap = sourceMap
        self.error = error
        self.exportsJSON = exportsJSON
    }
}

/// Module resolution configuration passed to `JSModuleCompiling.resolve`.
public struct JSResolveOptions: Codable, Sendable, Equatable {
    public let conditions: [String]
    public let mainFields: [String]
    public let extensions: [String]
    public let tsconfigPath: String?
    public let aliases: [String: String]

    public init(
        conditions: [String] = [],
        mainFields: [String] = [],
        extensions: [String] = [],
        tsconfigPath: String? = nil,
        aliases: [String: String] = [:]
    ) {
        self.conditions = conditions
        self.mainFields = mainFields
        self.extensions = extensions
        self.tsconfigPath = tsconfigPath
        self.aliases = aliases
    }
}

/// Configuration for CJS-to-ESM dependency prebundling.
public struct PrebundleOptions: Codable, Sendable, Equatable {
    public let entryPoints: [String]
    public let projectRoot: String
    public let outDir: String
    public let conditions: [String]
    public let aliases: [String: String]
    public let defines: [String: String]
    public let external: [String]
    public let sourcemap: Bool
    public let minify: Bool

    public init(
        entryPoints: [String] = [],
        projectRoot: String,
        outDir: String,
        conditions: [String] = ["browser", "module", "import", "default"],
        aliases: [String: String] = [:],
        defines: [String: String] = ["process.env.NODE_ENV": "\"development\""],
        external: [String] = [],
        sourcemap: Bool = true,
        minify: Bool = false
    ) {
        self.entryPoints = entryPoints
        self.projectRoot = projectRoot
        self.outDir = outDir
        self.conditions = conditions
        self.aliases = aliases
        self.defines = defines
        self.external = external
        self.sourcemap = sourcemap
        self.minify = minify
    }
}

/// Summary produced after prebundling third-party dependencies.
public struct PrebundleReport: Codable, Sendable, Equatable {
    public let exitCode: Int32
    public let bundledFiles: [String]
    public let depHash: String?
    public let metadataJSON: String?
    public let warnings: [String]
    public let error: String?

    public init(
        exitCode: Int32 = 0,
        bundledFiles: [String] = [],
        depHash: String? = nil,
        metadataJSON: String? = nil,
        warnings: [String] = [],
        error: String? = nil
    ) {
        self.exitCode = exitCode
        self.bundledFiles = bundledFiles
        self.depHash = depHash
        self.metadataJSON = metadataJSON
        self.warnings = warnings
        self.error = error
    }
}

/// Result returned after securely extracting an npm `.tgz` tarball.
public struct ArchiveExtractResult: Codable, Sendable, Equatable {
    public let status: String
    public let reason: String?
    public let blockedFiles: [String]
    public let wasmFiles: [String]
    public let extractedFileCount: Int
    public let extractedBytes: UInt64

    public init(
        status: String,
        reason: String? = nil,
        blockedFiles: [String] = [],
        wasmFiles: [String] = [],
        extractedFileCount: Int = 0,
        extractedBytes: UInt64 = 0
    ) {
        self.status = status
        self.reason = reason
        self.blockedFiles = blockedFiles
        self.wasmFiles = wasmFiles
        self.extractedFileCount = extractedFileCount
        self.extractedBytes = extractedBytes
    }
}

/// Proxy forwarding rule for the local dev server.
public struct DevServerProxyRule: Codable, Sendable, Equatable {
    public let prefix: String
    public let target: String
    public let changeOrigin: Bool
    public let rewritePrefix: String?

    public init(
        prefix: String,
        target: String,
        changeOrigin: Bool = true,
        rewritePrefix: String? = nil
    ) {
        self.prefix = prefix
        self.target = target
        self.changeOrigin = changeOrigin
        self.rewritePrefix = rewritePrefix
    }
}

/// Configuration sent over XPC to start the worker dev server.
public struct DevServerConfig: Codable, Sendable, Equatable {
    public let rootPath: String
    public let port: UInt16
    public let allowLAN: Bool
    public let publicDir: String?
    public let entryHTML: String?
    public let workspaceRoots: [String]
    public let aliases: [String: String]
    public let defines: [String: String]
    public let proxyRules: [DevServerProxyRule]

    public init(
        rootPath: String,
        port: UInt16 = 0,
        allowLAN: Bool = false,
        publicDir: String? = nil,
        entryHTML: String? = nil,
        workspaceRoots: [String] = [],
        aliases: [String: String] = [:],
        defines: [String: String] = [:],
        proxyRules: [DevServerProxyRule] = []
    ) {
        self.rootPath = rootPath
        self.port = port
        self.allowLAN = allowLAN
        self.publicDir = publicDir
        self.entryHTML = entryHTML
        self.workspaceRoots = workspaceRoots
        self.aliases = aliases
        self.defines = defines
        self.proxyRules = proxyRules
    }
}

/// Live dev server status reported by `BunRuntimeWorker`.
public struct DevServerStatus: Codable, Sendable, Equatable {
    public let running: Bool
    public let port: UInt16
    public let allowLAN: Bool
    public let rootPath: String
    public let urlString: String?
    public let lanURLString: String?
    public let lastError: String?
    public let hmrClientCount: Int
    public let updatedAtMs: Int64

    public init(
        running: Bool,
        port: UInt16 = 0,
        allowLAN: Bool = false,
        rootPath: String = "",
        urlString: String? = nil,
        lanURLString: String? = nil,
        lastError: String? = nil,
        hmrClientCount: Int = 0,
        updatedAtMs: Int64 = 0
    ) {
        self.running = running
        self.port = port
        self.allowLAN = allowLAN
        self.rootPath = rootPath
        self.urlString = urlString
        self.lanURLString = lanURLString
        self.lastError = lastError
        self.hmrClientCount = hmrClientCount
        self.updatedAtMs = updatedAtMs
    }
}

/// Summary returned by `NpmInstaller` after `install`, `add`, or `remove`.
public struct InstallSummary: Codable, Sendable, Equatable {
    public let installedCount: Int
    public let reusedFromCacheCount: Int
    public let shimmedPackages: [String]
    public let skippedOptionalPackages: [String]
    public let skippedLifecycleScriptCount: Int
    public let warnings: [String]
    public let lockfilePath: String

    public init(
        installedCount: Int,
        reusedFromCacheCount: Int = 0,
        shimmedPackages: [String] = [],
        skippedOptionalPackages: [String] = [],
        skippedLifecycleScriptCount: Int = 0,
        warnings: [String] = [],
        lockfilePath: String
    ) {
        self.installedCount = installedCount
        self.reusedFromCacheCount = reusedFromCacheCount
        self.shimmedPackages = shimmedPackages
        self.skippedOptionalPackages = skippedOptionalPackages
        self.skippedLifecycleScriptCount = skippedLifecycleScriptCount
        self.warnings = warnings
        self.lockfilePath = lockfilePath
    }
}
