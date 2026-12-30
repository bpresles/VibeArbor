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

// MARK: - Production Build & Bundling (M18)

/// Single entry input item for `ProductionBuildConfig`.
public struct ProductionBuildInput: Codable, Sendable, Equatable {
    public let name: String?
    public let `import`: String

    public init(name: String? = nil, import: String) {
        self.name = name
        self.import = `import`
    }
}

/// Resolution options passed to the production bundler (`rolldown`).
public struct ProductionBuildResolveConfig: Codable, Sendable, Equatable {
    public let alias: [String: String]
    public let extensions: [String]
    public let conditions: [String]
    public let mainFields: [String]
    public let dedupe: [String]
    public let tsconfigPath: String?

    public init(
        alias: [String: String] = [:],
        extensions: [String] = [],
        conditions: [String] = [],
        mainFields: [String] = [],
        dedupe: [String] = [],
        tsconfigPath: String? = nil
    ) {
        self.alias = alias
        self.extensions = extensions
        self.conditions = conditions
        self.mainFields = mainFields
        self.dedupe = dedupe
        self.tsconfigPath = tsconfigPath
    }
}

/// Configuration payload passed to `vibearbor_runtime_build_bundle`.
public struct ProductionBuildConfig: Codable, Sendable, Equatable {
    public let sandboxRoot: String
    public let cwd: String
    public let input: [ProductionBuildInput]
    public let outDir: String
    public let format: String
    public let platform: String
    public let minify: Bool
    public let sourcemap: String
    public let define: [String: String]
    public let external: [String]
    public let resolve: ProductionBuildResolveConfig
    public let splitting: Bool
    public let entryFileNames: String?
    public let chunkFileNames: String?
    public let assetFileNames: String?
    public let target: String?
    public let jsxImportSource: String?
    public let globalName: String?

    public init(
        sandboxRoot: String,
        cwd: String,
        input: [ProductionBuildInput],
        outDir: String = "dist",
        format: String = "esm",
        platform: String = "browser",
        minify: Bool = true,
        sourcemap: String = "false",
        define: [String: String] = [:],
        external: [String] = [],
        resolve: ProductionBuildResolveConfig = ProductionBuildResolveConfig(),
        splitting: Bool = true,
        entryFileNames: String? = nil,
        chunkFileNames: String? = nil,
        assetFileNames: String? = nil,
        target: String? = nil,
        jsxImportSource: String? = nil,
        globalName: String? = nil
    ) {
        self.sandboxRoot = sandboxRoot
        self.cwd = cwd
        self.input = input
        self.outDir = outDir
        self.format = format
        self.platform = platform
        self.minify = minify
        self.sourcemap = sourcemap
        self.define = define
        self.external = external
        self.resolve = resolve
        self.splitting = splitting
        self.entryFileNames = entryFileNames
        self.chunkFileNames = chunkFileNames
        self.assetFileNames = assetFileNames
        self.target = target
        self.jsxImportSource = jsxImportSource
        self.globalName = globalName
    }
}

/// Single emitted chunk or asset recorded in `ProductionBuildReport`.
public struct ProductionBuildOutputItem: Codable, Sendable, Equatable {
    public let fileName: String
    public let kind: String
    public let isEntry: Bool
    public let isDynamicEntry: Bool
    public let imports: [String]
    public let dynamicImports: [String]
    public let sizeBytes: Int
    public let sourceMapFile: String?

    public init(
        fileName: String,
        kind: String,
        isEntry: Bool = false,
        isDynamicEntry: Bool = false,
        imports: [String] = [],
        dynamicImports: [String] = [],
        sizeBytes: Int = 0,
        sourceMapFile: String? = nil
    ) {
        self.fileName = fileName
        self.kind = kind
        self.isEntry = isEntry
        self.isDynamicEntry = isDynamicEntry
        self.imports = imports
        self.dynamicImports = dynamicImports
        self.sizeBytes = sizeBytes
        self.sourceMapFile = sourceMapFile
    }
}

/// JSON report returned by `vibearbor_runtime_build_bundle`.
public struct ProductionBuildReport: Codable, Sendable, Equatable {
    public let exitCode: Int32
    public let outputs: [ProductionBuildOutputItem]
    public let warnings: [String]
    public let error: String?

    public init(
        exitCode: Int32 = 0,
        outputs: [ProductionBuildOutputItem] = [],
        warnings: [String] = [],
        error: String? = nil
    ) {
        self.exitCode = exitCode
        self.outputs = outputs
        self.warnings = warnings
        self.error = error
    }
}

/// Hook event payload dispatched from Rolldown (`resolve_id`, `load`, `transform`) to Swift.
public struct ProductionBundlerHookEvent: Codable, Sendable, Equatable {
    public let hook: String
    public let specifier: String?
    public let importer: String?
    public let isEntry: Bool?
    public let id: String?
    public let rawId: String?
    public let code: String?
    public let moduleType: String?

    public init(
        hook: String,
        specifier: String? = nil,
        importer: String? = nil,
        isEntry: Bool? = nil,
        id: String? = nil,
        rawId: String? = nil,
        code: String? = nil,
        moduleType: String? = nil
    ) {
        self.hook = hook
        self.specifier = specifier
        self.importer = importer
        self.isEntry = isEntry
        self.id = id
        self.rawId = rawId
        self.code = code
        self.moduleType = moduleType
    }
}

/// Response returned from Swift plugin hook handler back to Rolldown.
public struct ProductionBundlerHookResponse: Codable, Sendable, Equatable {
    public let resolvedId: String?
    public let external: Bool?
    public let code: String?
    public let moduleType: String?
    public let error: String?

    public init(
        resolvedId: String? = nil,
        external: Bool? = nil,
        code: String? = nil,
        moduleType: String? = nil,
        error: String? = nil
    ) {
        self.resolvedId = resolvedId
        self.external = external
        self.code = code
        self.moduleType = moduleType
        self.error = error
    }
}
