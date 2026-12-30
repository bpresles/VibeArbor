import CryptoKit
import Foundation
import JavaScriptCore
import VibeArborContracts

/// Orchestrates `vite build`, `vite build --ssr`, `bun build`, `rolldown`, and `rollup`
/// inside `SandboxPolicy` using `ProductionBundling` (`rolldown 1.6.0`), `TailwindCompilerHost`,
/// and a disposable `JSSession` for `vite.config.{ts,mts,js,mjs,cjs}` evaluation.
public enum ViteBuildOrchestrator: Sendable {
    public static let defaultAssetsInlineLimit = 4096

    private static let staticAssetExtensions: Set<String> = [
        "png", "svg", "jpg", "jpeg", "webp", "gif", "ico",
        "woff2", "woff", "ttf", "otf", "eot", "avif", "wasm",
    ]

    private static let nodeBuiltinNames: Set<String> = [
        "assert", "async_hooks", "buffer", "child_process", "cluster", "console",
        "constants", "crypto", "dgram", "diagnostics_channel", "dns", "domain",
        "events", "fs", "http", "http2", "https", "inspector", "module", "net",
        "os", "path", "perf_hooks", "process", "punycode", "querystring", "readline",
        "repl", "sqlite", "stream", "string_decoder", "sys", "timers", "tls",
        "trace_events", "tty", "url", "util", "v8", "vm", "wasi", "worker_threads",
        "zlib",
    ]

    public enum ViteBuildError: Error, LocalizedError, Sendable, Equatable {
        case message(String)

        public var errorDescription: String? {
            switch self {
            case let .message(msg):
                return msg
            }
        }
    }

    // MARK: - Parsed Config Models

    struct LoadedViteConfig {
        var base: String = "/"
        var publicDir: String? = "public"
        var hasPublicDirDisabled: Bool = false
        var outDir: String = "dist"
        var assetsDir: String = "assets"
        var sourcemap: String = "false"
        var minify: Bool = true
        var target: String?
        var emptyOutDir: Bool?
        var copyPublicDir: Bool = true
        var manifest: Bool = false
        var assetsInlineLimit: Int = ViteBuildOrchestrator.defaultAssetsInlineLimit
        var ssrEntry: String?
        var libEntry: String?
        var libFormats: [String] = []
        var libName: String?
        var libFileName: String?
        var rollupInputs: [ProductionBuildInput] = []
        var rollupExternal: [String] = []
        var rollupFormat: String?
        var entryFileNames: String?
        var chunkFileNames: String?
        var assetFileNames: String?
        var aliases: [String: String] = [:]
        var dedupe: [String] = []
        var define: [String: String] = [:]
        var ssrNoExternalAll: Bool = false
        var ssrNoExternal: [String] = []
        var warnings: [String] = []
        var configFilePath: String?
    }

    private struct ViteCLIFlags {
        var mode: String = "production"
        var outDir: String?
        var assetsDir: String?
        var base: String?
        var sourcemap: String?
        var minify: Bool?
        var emptyOutDir: Bool?
        var manifest: Bool?
        var ssrEntry: String?
        var configPath: String?
        var copyPublicDir: Bool?
    }

    private struct DirectBundlerFlags {
        var inputs: [String] = []
        var outDir: String?
        var outFile: String?
        var target: String?
        var format: String?
        var splitting: Bool?
        var minify: Bool?
        var sourcemap: String?
        var externals: [String] = []
        var defines: [String: String] = [:]
        var entryFileNames: String?
        var chunkFileNames: String?
        var assetFileNames: String?
        var globalName: String?
    }

    private final class BuildAssetCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var cssEntries: [(sourcePath: String, fileName: String, contentSize: Int)] = []
        private var staticAssets: [(sourcePath: String, fileName: String, contentSize: Int)] = []
        private var claimedFiles: Set<String> = []
        private var warnings: [String] = []

        func claimFile(_ fileName: String) -> Bool {
            lock.withLock {
                claimedFiles.insert(fileName).inserted
            }
        }

        func recordCSS(sourcePath: String, fileName: String, contentSize: Int) {
            lock.withLock {
                cssEntries.append((sourcePath, fileName, contentSize))
                claimedFiles.insert(fileName)
            }
        }

        func recordAsset(sourcePath: String, fileName: String, contentSize: Int) {
            lock.withLock {
                staticAssets.append((sourcePath, fileName, contentSize))
                claimedFiles.insert(fileName)
            }
        }

        func addWarning(_ warning: String) {
            lock.withLock { warnings.append(warning) }
        }

        func snapshot() -> (
            css: [(sourcePath: String, fileName: String, contentSize: Int)],
            assets: [(sourcePath: String, fileName: String, contentSize: Int)],
            warnings: [String]
        ) {
            lock.withLock { (css: cssEntries, assets: staticAssets, warnings: warnings) }
        }
    }

    // MARK: - Public Entrypoints

    public static func runViteBuild(
        args: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        moduleCompiler: any JSModuleCompiling,
        productionBundler: (any ProductionBundling)?,
        candidateScanner: (any TailwindCandidateScanning)? = nil,
        urlSession: URLSession,
        tailwindAssetsURL: URL?
    ) -> JSExecutionResult {
        guard let productionBundler else {
            return JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "vite build: production bundling requires VibeArborRuntimeFullFFI (available in VibeArborApp).\n"
            )
        }

        let safeCwd: String
        switch sandbox.resolvePath(cwd, relativeTo: cwd) {
        case let .success(resolved):
            safeCwd = resolved
        case let .failure(err):
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
        }

        let flags = parseViteCLIFlags(args)
        let safeMode: String
        switch sanitizeMode(flags.mode) {
        case let .success(mode):
            safeMode = mode
        case let .failure(err):
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
        }

        var config = loadViteConfig(
            cwd: safeCwd,
            mode: safeMode,
            isSSR: flags.ssrEntry != nil,
            explicitConfigPath: flags.configPath,
            env: env,
            sandbox: sandbox,
            moduleCompiler: moduleCompiler,
            urlSession: urlSession
        )

        if let base = flags.base { config.base = base }
        if let outDir = flags.outDir { config.outDir = outDir }
        if let assetsDir = flags.assetsDir { config.assetsDir = assetsDir }
        if let sourcemap = flags.sourcemap { config.sourcemap = sourcemap }
        if let minify = flags.minify { config.minify = minify }
        if let emptyOutDir = flags.emptyOutDir { config.emptyOutDir = emptyOutDir }
        if let manifest = flags.manifest { config.manifest = manifest }
        if let copyPublicDir = flags.copyPublicDir { config.copyPublicDir = copyPublicDir }
        if let ssrEntry = flags.ssrEntry { config.ssrEntry = ssrEntry }

        let normalizedBase = normalizeBaseURL(config.base)
        let isSSR = config.ssrEntry != nil && !(config.ssrEntry?.isEmpty ?? true)

        // Validate assetsDir and filename templates strictly inside outDir
        let cleanAssetsDir: String
        switch validateRelativeOutputSubpath(config.assetsDir.isEmpty ? "assets" : config.assetsDir, label: "assetsDir") {
        case let .success(dir):
            cleanAssetsDir = dir.isEmpty ? "assets" : dir
        case let .failure(err):
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
        }

        for (label, rawTpl) in [
            ("entryFileNames", config.entryFileNames),
            ("chunkFileNames", config.chunkFileNames),
            ("assetFileNames", config.assetFileNames),
        ] {
            if let rawTpl, !rawTpl.isEmpty,
               case let .failure(err) = validateRelativeOutputSubpath(rawTpl, label: label)
            {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
            }
        }

        // Validate outDir strictly inside sandboxRoot (refusing sandboxRoot itself, cwd, ancestor of cwd, .git, db)
        let safeOutDir: String
        switch resolveOutDirSafely(config.outDir, cwd: safeCwd, sandbox: sandbox) {
        case let .success(dir):
            safeOutDir = dir
        case let .failure(err):
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
        }

        // Clean outDir when emptyOutDir is enabled (default true when inside safeCwd)
        let shouldEmptyOutDir = config.emptyOutDir ?? safeOutDir.hasPrefix(safeCwd + "/")
        if shouldEmptyOutDir {
            if let cleanErr = cleanDirectoryContents(atPath: safeOutDir, cwd: safeCwd, sandbox: sandbox) {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(cleanErr)\n")
            }
        }
        try? FileManager.default.createDirectory(atPath: safeOutDir, withIntermediateDirectories: true)

        // Build define map (NODE_ENV + import.meta.env.* + VITE_* only)
        let defines = buildDefineMap(
            projectRoot: safeCwd,
            mode: safeMode,
            base: normalizedBase,
            isSSR: isSSR,
            env: env,
            configDefines: config.define
        )

        var warnings = config.warnings
        if isSSR {
            return executeSSRBuild(
                ssrEntry: config.ssrEntry ?? "",
                config: config,
                safeCwd: safeCwd,
                safeOutDir: safeOutDir,
                cleanAssetsDir: cleanAssetsDir,
                defines: defines,
                warnings: warnings,
                sandbox: sandbox,
                moduleCompiler: moduleCompiler,
                productionBundler: productionBundler,
                candidateScanner: candidateScanner,
                tailwindAssetsURL: tailwindAssetsURL
            )
        }

        // Client mode
        var copiedPublicFiles: [String] = []
        if config.copyPublicDir && !config.hasPublicDirDisabled, let rawPublic = config.publicDir, !rawPublic.isEmpty {
            switch copyPublicDir(
                publicDir: rawPublic,
                cwd: safeCwd,
                outDir: safeOutDir,
                sandbox: sandbox
            ) {
            case let .success(copied):
                copiedPublicFiles = copied
            case let .failure(err):
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
            }
        }

        let indexHTMLPath = (safeCwd as NSString).appendingPathComponent("index.html")
        let hasIndexHTML = FileManager.default.fileExists(atPath: indexHTMLPath)
        var rawHTML: String?
        var htmlScriptEntries: [ProductionBuildInput] = []
        var htmlStyleLinks: [String] = []

        if config.rollupInputs.isEmpty && config.libEntry == nil && hasIndexHTML {
            guard case let .success(safeHTMLPath) = sandbox.resolvePath(indexHTMLPath, relativeTo: safeCwd),
                  !TailwindCompilerHost.containsDeniedPathPattern(safeHTMLPath),
                  let htmlContents = try? String(contentsOfFile: safeHTMLPath, encoding: .utf8)
            else {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "vite build: unable to read index.html inside sandbox.\n")
            }
            rawHTML = htmlContents
            let parsedHTML = parseHTMLReferences(htmlContents)
            for scriptSrc in parsedHTML.moduleScripts {
                if let resolved = resolveHTMLReferencePath(scriptSrc, cwd: safeCwd, sandbox: sandbox) {
                    let baseName = ((resolved as NSString).lastPathComponent as NSString).deletingPathExtension
                    htmlScriptEntries.append(ProductionBuildInput(name: baseName.isEmpty ? "index" : baseName, import: resolved))
                }
            }
            htmlStyleLinks = parsedHTML.stylesheets
        }

        let inputs: [ProductionBuildInput]
        if !config.rollupInputs.isEmpty {
            inputs = config.rollupInputs
        } else if let libEntry = config.libEntry, !libEntry.isEmpty {
            inputs = [ProductionBuildInput(name: config.libName ?? "index", import: libEntry)]
        } else if !htmlScriptEntries.isEmpty {
            inputs = htmlScriptEntries
        } else {
            return JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "vite build: could not find entry module in index.html or build.rollupOptions.input.\n"
            )
        }

        let collector = BuildAssetCollector()
        let tailwindHost = TailwindCompilerHost(
            assetsDirectoryURL: tailwindAssetsURL,
            moduleCompiler: moduleCompiler,
            candidateScanner: candidateScanner ?? NoOpTailwindCandidateScanner()
        )
        defer { tailwindHost.evictCaches() }

        // Compile any <link rel="stylesheet"> referenced directly from index.html
        var htmlEmittedCSSFiles: [String] = []
        for href in htmlStyleLinks {
            if let resolvedCSS = resolveHTMLReferencePath(href, cwd: safeCwd, sandbox: sandbox) {
                let compiled = compileAndEmitCSS(
                    cssPath: resolvedCSS,
                    projectRoot: safeCwd,
                    outDir: safeOutDir,
                    assetsDir: cleanAssetsDir,
                    minify: config.minify,
                    sandbox: sandbox,
                    tailwindHost: tailwindHost,
                    collector: collector
                )
                switch compiled {
                case let .success(fileName):
                    htmlEmittedCSSFiles.append(fileName)
                case let .failure(err):
                    return JSExecutionResult(exitCode: 1, stdout: "", stderr: "vite build CSS error: \(err.localizedDescription)\n")
                }
            }
        }

        let pluginHandler = makeClientPluginHandler(
            projectRoot: safeCwd,
            outDir: safeOutDir,
            assetsDir: cleanAssetsDir,
            base: normalizedBase,
            minify: config.minify,
            assetsInlineLimit: config.assetsInlineLimit,
            aliases: config.aliases,
            sandbox: sandbox,
            moduleCompiler: moduleCompiler,
            tailwindHost: tailwindHost,
            collector: collector
        )

        let entryPattern = config.entryFileNames ?? "\(cleanAssetsDir)/[name]-[hash].js"
        let chunkPattern = config.chunkFileNames ?? "\(cleanAssetsDir)/[name]-[hash].js"
        let assetPattern = config.assetFileNames ?? "\(cleanAssetsDir)/[name]-[hash][extname]"
        let format = config.rollupFormat ?? config.libFormats.first ?? "esm"

        let buildConfig = ProductionBuildConfig(
            sandboxRoot: sandbox.resolvedRoot,
            cwd: safeCwd,
            input: inputs,
            outDir: safeOutDir,
            format: format,
            platform: "browser",
            minify: config.minify,
            sourcemap: config.sourcemap,
            define: defines,
            external: config.rollupExternal,
            resolve: ProductionBuildResolveConfig(
                alias: config.aliases,
                dedupe: config.dedupe
            ),
            splitting: format == "esm",
            entryFileNames: entryPattern,
            chunkFileNames: chunkPattern,
            assetFileNames: assetPattern,
            target: config.target,
            globalName: config.libName
        )

        let report = productionBundler.buildBundle(config: buildConfig, pluginHandler: pluginHandler)
        warnings.append(contentsOf: report.warnings)
        let collected = collector.snapshot()
        warnings.append(contentsOf: collected.warnings)

        guard report.exitCode == 0 else {
            let errText = report.error ?? "vite build failed with code \(report.exitCode)"
            return JSExecutionResult(exitCode: report.exitCode, stdout: "", stderr: "\(errText)\n")
        }

        // Rewrite index.html
        if let rawHTML {
            let rewritten = rewriteIndexHTML(
                rawHTML,
                base: normalizedBase,
                outputs: report.outputs,
                cssFiles: Array(Set(htmlEmittedCSSFiles + collected.css.map(\.fileName))).sorted()
            )
            let outHTMLPath = (safeOutDir as NSString).appendingPathComponent("index.html")
            do {
                try rewritten.write(toFile: outHTMLPath, atomically: true, encoding: .utf8)
            } catch {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "vite build: failed to write index.html: \(error.localizedDescription)\n")
            }
        }

        // Write .vite/manifest.json when enabled
        if config.manifest {
            if let manifestErr = writeViteManifest(
                outDir: safeOutDir,
                cwd: safeCwd,
                inputs: inputs,
                outputs: report.outputs,
                cssEntries: collected.css,
                assetEntries: collected.assets
            ) {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(manifestErr)\n")
            }
        }

        var lines: [String] = ["vite (VibeArbor/rolldown) building for \(safeMode)..."]
        for warning in warnings {
            lines.append("warning: \(warning)")
        }
        for item in report.outputs {
            lines.append("  \(item.fileName)  (\(item.sizeBytes) B)")
        }
        for cssItem in collected.css {
            lines.append("  \(cssItem.fileName)  (\(cssItem.contentSize) B)")
        }
        for assetItem in collected.assets {
            lines.append("  \(assetItem.fileName)  (\(assetItem.contentSize) B)")
        }
        if !copiedPublicFiles.isEmpty {
            lines.append("  copied \(copiedPublicFiles.count) public asset(s)")
        }
        lines.append("✓ built in \(config.outDir)/")
        return JSExecutionResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n", stderr: "")
    }

    public static func runDirectBundler(
        tool: String,
        args: [String],
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        moduleCompiler: any JSModuleCompiling,
        productionBundler: (any ProductionBundling)?,
        candidateScanner: (any TailwindCandidateScanning)? = nil,
        urlSession: URLSession,
        tailwindAssetsURL: URL?
    ) -> JSExecutionResult {
        if args.contains("--version") || args.contains("-v") {
            let banner: String
            switch tool {
            case "rolldown":
                banner = "rolldown 1.6.0-vibearbor\n"
            case "rollup":
                banner = "rollup 4.x-vibearbor (rolldown 1.6.0)\n"
            default:
                banner = "bun build (rolldown 1.6.0-vibearbor)\n"
            }
            return JSExecutionResult(exitCode: 0, stdout: banner, stderr: "")
        }

        if args.isEmpty {
            let banner: String
            switch tool {
            case "rolldown":
                banner = "rolldown 1.6.0-vibearbor\n"
            case "rollup":
                banner = "rollup 4.x-vibearbor (rolldown 1.6.0)\n"
            default:
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "usage: bun build <entry...> [--outdir <dir> | --outfile <file>] [--target browser|bun|node] [--format esm|cjs|iife] [--splitting] [--minify] [--sourcemap] [--external <pkg>] [--define K=V]\n")
            }
            return JSExecutionResult(exitCode: 0, stdout: banner, stderr: "")
        }

        guard let productionBundler else {
            return JSExecutionResult(
                exitCode: 1,
                stdout: "",
                stderr: "\(tool): production bundling requires VibeArborRuntimeFullFFI (available in VibeArborApp).\n"
            )
        }

        let safeCwd: String
        switch sandbox.resolvePath(cwd, relativeTo: cwd) {
        case let .success(resolved):
            safeCwd = resolved
        case let .failure(err):
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
        }

        let flags = parseDirectBundlerFlags(tool: tool, args: args)
        guard !flags.inputs.isEmpty else {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(tool): missing input entry file(s).\n")
        }

        for (label, rawTpl) in [
            ("entryFileNames", flags.entryFileNames),
            ("chunkFileNames", flags.chunkFileNames),
            ("assetFileNames", flags.assetFileNames),
        ] {
            if let rawTpl, !rawTpl.isEmpty,
               case let .failure(err) = validateRelativeOutputSubpath(rawTpl, label: label)
            {
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
            }
        }

        // Resolve outDir + entryFileNames from --outfile or --outdir
        var outDirRaw = flags.outDir ?? "dist"
        var entryFileNames = flags.entryFileNames
        if let outFile = flags.outFile, !outFile.isEmpty {
            switch sandbox.resolvePath(outFile, relativeTo: safeCwd) {
            case let .success(safeOutFile):
                let parent = (safeOutFile as NSString).deletingLastPathComponent
                let fileName = (safeOutFile as NSString).lastPathComponent
                outDirRaw = parent
                if entryFileNames == nil && !fileName.isEmpty {
                    entryFileNames = fileName
                }
            case let .failure(err):
                return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
            }
        }

        let safeOutDir: String
        switch resolveOutDirSafely(outDirRaw, cwd: safeCwd, sandbox: sandbox) {
        case let .success(dir):
            safeOutDir = dir
        case let .failure(err):
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
        }
        try? FileManager.default.createDirectory(atPath: safeOutDir, withIntermediateDirectories: true)

        let platform: String
        switch (flags.target ?? "browser").lowercased() {
        case "node", "bun":
            platform = "node"
        case "neutral":
            platform = "neutral"
        default:
            platform = "browser"
        }

        let format = (flags.format ?? (platform == "node" ? "esm" : "esm")).lowercased()
        let splitting = flags.splitting ?? (format == "esm" && flags.outFile == nil)
        let minify = flags.minify ?? false
        let sourcemap = flags.sourcemap ?? "false"

        var defines = flags.defines
        if defines["process.env.NODE_ENV"] == nil {
            defines["process.env.NODE_ENV"] = "\"production\""
        }

        let collector = BuildAssetCollector()
        let tailwindHost = TailwindCompilerHost(
            assetsDirectoryURL: tailwindAssetsURL,
            moduleCompiler: moduleCompiler,
            candidateScanner: candidateScanner ?? NoOpTailwindCandidateScanner()
        )
        defer { tailwindHost.evictCaches() }

        let pluginHandler = makeClientPluginHandler(
            projectRoot: safeCwd,
            outDir: safeOutDir,
            assetsDir: "assets",
            base: "/",
            minify: minify,
            assetsInlineLimit: defaultAssetsInlineLimit,
            aliases: [:],
            sandbox: sandbox,
            moduleCompiler: moduleCompiler,
            tailwindHost: tailwindHost,
            collector: collector
        )

        let buildConfig = ProductionBuildConfig(
            sandboxRoot: sandbox.resolvedRoot,
            cwd: safeCwd,
            input: flags.inputs.map { ProductionBuildInput(import: $0) },
            outDir: safeOutDir,
            format: format,
            platform: platform,
            minify: minify,
            sourcemap: sourcemap,
            define: defines,
            external: flags.externals,
            resolve: ProductionBuildResolveConfig(),
            splitting: splitting,
            entryFileNames: entryFileNames ?? "[name].js",
            chunkFileNames: flags.chunkFileNames ?? "[name]-[hash].js",
            assetFileNames: flags.assetFileNames ?? "assets/[name]-[hash][extname]",
            globalName: flags.globalName
        )

        let report = productionBundler.buildBundle(config: buildConfig, pluginHandler: pluginHandler)
        if report.exitCode != 0 {
            let errText = report.error ?? "\(tool) build failed with code \(report.exitCode)"
            return JSExecutionResult(exitCode: report.exitCode, stdout: "", stderr: "\(errText)\n")
        }

        var lines: [String] = []
        for item in report.outputs {
            lines.append("  \(item.fileName)  (\(item.sizeBytes) B)")
        }
        if lines.isEmpty {
            lines.append("bundled into \(outDirRaw)")
        }
        _ = env
        _ = urlSession
        return JSExecutionResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n", stderr: "")
    }

    // MARK: - SSR Build

    private static func executeSSRBuild(
        ssrEntry: String,
        config: LoadedViteConfig,
        safeCwd: String,
        safeOutDir: String,
        cleanAssetsDir: String,
        defines: [String: String],
        warnings: [String],
        sandbox: SandboxPolicy,
        moduleCompiler: any JSModuleCompiling,
        productionBundler: any ProductionBundling,
        candidateScanner: (any TailwindCandidateScanning)?,
        tailwindAssetsURL: URL?
    ) -> JSExecutionResult {
        var externals = config.rollupExternal
        if !config.ssrNoExternalAll {
            for builtin in nodeBuiltinNames {
                if !externals.contains(builtin) {
                    externals.append(builtin)
                }
            }
            for dep in readPackageDependencyNames(cwd: safeCwd) {
                if !config.ssrNoExternal.contains(dep) && !externals.contains(dep) {
                    externals.append(dep)
                }
            }
        }
        // Always keep `node:*` and `bun:*` externalized in SSR builds
        externals.append("node:*")
        externals.append("bun:*")

        let pkgType = readPackageType(cwd: safeCwd)
        let format: String
        if let explicitFmt = config.rollupFormat {
            format = explicitFmt
        } else if ssrEntry.hasSuffix(".cjs") || ssrEntry.hasSuffix(".cts") {
            format = "cjs"
        } else if pkgType == "commonjs" && ssrEntry.hasSuffix(".js") {
            format = "cjs"
        } else {
            format = "esm"
        }

        let collector = BuildAssetCollector()
        let tailwindHost = TailwindCompilerHost(
            assetsDirectoryURL: tailwindAssetsURL,
            moduleCompiler: moduleCompiler,
            candidateScanner: candidateScanner ?? NoOpTailwindCandidateScanner()
        )
        defer { tailwindHost.evictCaches() }

        let pluginHandler = makeClientPluginHandler(
            projectRoot: safeCwd,
            outDir: safeOutDir,
            assetsDir: cleanAssetsDir,
            base: normalizeBaseURL(config.base),
            minify: config.minify,
            assetsInlineLimit: config.assetsInlineLimit,
            aliases: config.aliases,
            sandbox: sandbox,
            moduleCompiler: moduleCompiler,
            tailwindHost: tailwindHost,
            collector: collector,
            isSSR: true
        )

        let entryName = ((ssrEntry as NSString).lastPathComponent as NSString).deletingPathExtension
        let defaultEntryFilename = format == "cjs" ? "[name].cjs" : "[name].js"

        let buildConfig = ProductionBuildConfig(
            sandboxRoot: sandbox.resolvedRoot,
            cwd: safeCwd,
            input: [ProductionBuildInput(name: entryName.isEmpty ? "entry-server" : entryName, import: ssrEntry)],
            outDir: safeOutDir,
            format: format,
            platform: "node",
            minify: config.minify,
            sourcemap: config.sourcemap,
            define: defines,
            external: externals,
            resolve: ProductionBuildResolveConfig(
                alias: config.aliases,
                dedupe: config.dedupe
            ),
            splitting: false,
            entryFileNames: config.entryFileNames ?? defaultEntryFilename,
            chunkFileNames: config.chunkFileNames,
            assetFileNames: config.assetFileNames,
            target: config.target
        )

        let report = productionBundler.buildBundle(config: buildConfig, pluginHandler: pluginHandler)
        var allWarnings = warnings + report.warnings
        allWarnings.append(contentsOf: collector.snapshot().warnings)

        guard report.exitCode == 0 else {
            let errText = report.error ?? "vite build --ssr failed with code \(report.exitCode)"
            return JSExecutionResult(exitCode: report.exitCode, stdout: "", stderr: "\(errText)\n")
        }

        var lines: [String] = ["vite (VibeArbor/rolldown) building SSR bundle (\(format))..."]
        for w in allWarnings {
            lines.append("warning: \(w)")
        }
        for item in report.outputs {
            lines.append("  \(item.fileName)  (\(item.sizeBytes) B)")
        }
        lines.append("✓ SSR bundle built in \(config.outDir)/")
        return JSExecutionResult(exitCode: 0, stdout: lines.joined(separator: "\n") + "\n", stderr: "")
    }

    // MARK: - Vite Config Evaluation in Disposable Sandboxed JSSession

    static func loadViteConfig(
        cwd: String,
        mode: String,
        isSSR: Bool,
        explicitConfigPath: String?,
        env: [String: String],
        sandbox: SandboxPolicy,
        moduleCompiler: any JSModuleCompiling,
        urlSession: URLSession
    ) -> LoadedViteConfig {
        var result = LoadedViteConfig()
        let candidates: [String]
        if let explicitConfigPath, !explicitConfigPath.isEmpty {
            candidates = [explicitConfigPath]
        } else {
            candidates = [
                "vite.config.ts",
                "vite.config.mts",
                "vite.config.js",
                "vite.config.mjs",
                "vite.config.cjs",
            ]
        }

        var foundConfigPath: String?
        for rel in candidates {
            if case let .success(safePath) = sandbox.resolvePath(rel, relativeTo: cwd),
               !TailwindCompilerHost.containsDeniedPathPattern(safePath),
               FileManager.default.fileExists(atPath: safePath)
            {
                foundConfigPath = safePath
                break
            }
        }

        guard let configPath = foundConfigPath,
              let source = try? String(contentsOfFile: configPath, encoding: .utf8)
        else {
            return result
        }
        result.configFilePath = configPath

        let tx = moduleCompiler.transform(
            source: source,
            filename: configPath,
            mode: .workerCJS,
            jsxRuntime: nil,
            defineJSON: nil
        )
        let compiledCode: String
        if tx.exitCode == 0 && !tx.code.isEmpty {
            compiledCode = tx.code
        } else {
            compiledCode = FallbackScriptTransformer.transformToWorkerCJS(source: source, filename: configPath)
        }

        guard let session = JSSession(
            cwd: cwd,
            argv: ["node", configPath],
            env: env,
            sandbox: sandbox,
            urlSession: urlSession,
            moduleCompiler: moduleCompiler,
            invokedTool: "node",
            stripTypesEnabled: true
        ) else {
            result.warnings.append("Failed to allocate JSSession to evaluate \(configPath); using defaults.")
            return result
        }
        defer { session.closeAll() }

        let dotEnvForLoadEnv = loadProductionDotEnv(rootPath: cwd, mode: mode, baseEnv: env).serverEnv
        let dotEnvJSON: String = {
            guard let data = try? JSONSerialization.data(withJSONObject: dotEnvForLoadEnv),
                  let s = String(data: data, encoding: .utf8)
            else {
                return "{}"
            }
            return s
        }()

        let modeJSON = jsonStringLiteral(mode) ?? "\"production\""
        let cwdJSON = jsonStringLiteral(cwd) ?? "\"\""
        let configPathJSON = jsonStringLiteral(configPath) ?? "\"vite.config.ts\""
        let isSSRJS = isSSR ? "true" : "false"

        let wrapperJS = """
        (function() {
          const __origRequire = globalThis.require;
          const __warnings = [];
          const __dotEnv = \(dotEnvJSON);
          const __knownPluginNames = new Set([
            "vite:react", "vite:react-babel", "vite:react-refresh", "vite:react-swc",
            "vite:tailwindcss", "@tailwindcss/vite", "@tailwindcss/vite:scan", "@tailwindcss/vite:generate"
          ]);
          const __viteStub = {
            defineConfig(cfg) { return cfg; },
            mergeConfig(defaults, overrides) {
              if (!defaults || typeof defaults !== "object") return overrides;
              if (!overrides || typeof overrides !== "object") return defaults;
              const out = Object.assign({}, defaults);
              for (const k of Object.keys(overrides)) {
                const dv = defaults[k], ov = overrides[k];
                if (Array.isArray(dv) && Array.isArray(ov)) out[k] = dv.concat(ov);
                else if (dv && ov && typeof dv === "object" && typeof ov === "object" && !Array.isArray(dv) && !Array.isArray(ov)) {
                  out[k] = __viteStub.mergeConfig(dv, ov);
                } else {
                  out[k] = ov;
                }
              }
              return out;
            },
            loadEnv(m, envDir, prefixes) {
              const allowed = prefixes === undefined ? ["VITE_"] : (Array.isArray(prefixes) ? prefixes : [prefixes]);
              const out = {};
              for (const k of Object.keys(__dotEnv)) {
                if (allowed.some((p) => p === "" || k.startsWith(p))) {
                  out[k] = __dotEnv[k];
                }
              }
              return out;
            },
            normalizePath(p) { return String(p || "").replace(/\\\\/g, "/"); },
            searchForWorkspaceRoot(d) { return d; }
          };

          globalThis.require = function(id) {
            if (id === "vite") return __viteStub;
            if (id === "@vitejs/plugin-react" || id === "@vitejs/plugin-react-swc") {
              const fn = function() { return { name: "vite:react" }; };
              fn.default = fn;
              return fn;
            }
            if (id === "@tailwindcss/vite") {
              const fn = function() { return { name: "vite:tailwindcss" }; };
              fn.default = fn;
              return fn;
            }
            if (typeof id === "string" && !id.startsWith(".") && !id.startsWith("/")) {
              try {
                if (typeof __origRequire === "function") return __origRequire(id);
              } catch (_) {}
              __warnings.push("Ignoring unsupported Vite plugin/package '" + id + "' in vite.config.");
              const noopPlugin = function() { return { name: id }; };
              noopPlugin.default = noopPlugin;
              return noopPlugin;
            }
            if (typeof __origRequire === "function") return __origRequire(id);
            throw new Error("Cannot require '" + id + "'");
          };

          const module = { exports: {} };
          const exports = module.exports;
          const __filename = \(configPathJSON);
          const __dirname = \(cwdJSON);
          globalThis.__vaViteConfigResult = null;
          globalThis.__vaViteConfigError = null;
          globalThis.__vaViteConfigWarnings = __warnings;

          try {
            const fn = new Function("require", "module", "exports", "__filename", "__dirname", \(jsonStringLiteral(compiledCode) ?? "\"\""));
            fn(globalThis.require, module, exports, __filename, __dirname);
            let exported = module.exports && module.exports.__esModule ? module.exports.default : (module.exports && module.exports.default !== undefined ? module.exports.default : module.exports);
            if (typeof exported === "function") {
              exported = exported({ command: "build", mode: \(modeJSON), isSsrBuild: \(isSSRJS), isPreview: false });
            }
            Promise.resolve(exported).then(function(cfg) {
              if (cfg && Array.isArray(cfg.plugins)) {
                const flat = cfg.plugins.flat ? cfg.plugins.flat(Infinity) : cfg.plugins;
                for (const p of flat) {
                  if (p && typeof p === "object" && typeof p.name === "string" && !__knownPluginNames.has(p.name)) {
                    __warnings.push("Vite plugin '" + p.name + "' is not executed natively; continuing with Rolldown build.");
                  }
                }
              }
              globalThis.__vaViteConfigResult = cfg || {};
            }).catch(function(err) {
              globalThis.__vaViteConfigError = String(err && err.stack ? err.stack : err);
            });
          } catch (err) {
            globalThis.__vaViteConfigError = String(err && err.stack ? err.stack : err);
          }
        })();
        """

        _ = session.evaluateScript(wrapperJS, sourceURL: URL(fileURLWithPath: configPath))
        _ = session.drainUntilIdle(timeout: 2.0)

        let extracted: (cfgJSON: String?, err: String?, warnings: [String]) = session.eventLoop.performSync {
            guard let ctx = session.context else { return (nil, nil, []) }
            let errVal = ctx.objectForKeyedSubscript("__vaViteConfigError")
            let errStr = (errVal != nil && !errVal!.isNull && !errVal!.isUndefined) ? errVal!.toString() : nil
            let warnVal = ctx.objectForKeyedSubscript("__vaViteConfigWarnings")
            let warnList = (warnVal?.toArray() as? [String]) ?? []

            let cfgVal = ctx.objectForKeyedSubscript("__vaViteConfigResult")
            guard let cfgVal, !cfgVal.isNull, !cfgVal.isUndefined else {
                return (nil, errStr, warnList)
            }
            let stringify = ctx.evaluateScript("JSON.stringify")
            let jsonStr = stringify?.call(withArguments: [cfgVal])?.toString()
            return (jsonStr, errStr, warnList)
        } ?? (nil, nil, [])

        result.warnings.append(contentsOf: extracted.warnings)
        if let err = extracted.err, !err.isEmpty {
            result.warnings.append("Failed to evaluate \(configPath): \(err)")
            return result
        }
        guard let cfgJSON = extracted.cfgJSON,
              let data = cfgJSON.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return result
        }

        if let base = dict["base"] as? String, !base.isEmpty {
            result.base = base
        }
        if let pubBool = dict["publicDir"] as? Bool, pubBool == false {
            result.hasPublicDirDisabled = true
            result.publicDir = nil
        } else if let pubStr = dict["publicDir"] as? String {
            result.publicDir = pubStr
        }

        if let defineDict = dict["define"] as? [String: Any] {
            for (k, v) in defineDict {
                if let serialized = jsonEncodeDefineValue(v) {
                    result.define[k] = serialized
                }
            }
        }

        if let resolveDict = dict["resolve"] as? [String: Any] {
            if let aliasDict = resolveDict["alias"] as? [String: String] {
                for (k, v) in aliasDict {
                    result.aliases[k] = resolveAliasTarget(v, cwd: cwd, sandbox: sandbox)
                }
            } else if let aliasArr = resolveDict["alias"] as? [[String: Any]] {
                for item in aliasArr {
                    if let find = item["find"] as? String, let replacement = item["replacement"] as? String {
                        result.aliases[find] = resolveAliasTarget(replacement, cwd: cwd, sandbox: sandbox)
                    }
                }
            }
            if let dedupeArr = resolveDict["dedupe"] as? [String] {
                result.dedupe = dedupeArr
            }
        }

        if let ssrDict = dict["ssr"] as? [String: Any] {
            if let noExtBool = ssrDict["noExternal"] as? Bool {
                result.ssrNoExternalAll = noExtBool
            } else if let noExtStr = ssrDict["noExternal"] as? String {
                result.ssrNoExternal = [noExtStr]
            } else if let noExtArr = ssrDict["noExternal"] as? [String] {
                result.ssrNoExternal = noExtArr
            }
        }

        if let buildDict = dict["build"] as? [String: Any] {
            if let outDir = buildDict["outDir"] as? String, !outDir.isEmpty {
                result.outDir = outDir
            }
            if let assetsDir = buildDict["assetsDir"] as? String, !assetsDir.isEmpty {
                result.assetsDir = assetsDir
            }
            if let smBool = buildDict["sourcemap"] as? Bool {
                result.sourcemap = smBool ? "linked" : "false"
            } else if let smStr = buildDict["sourcemap"] as? String {
                result.sourcemap = smStr
            }
            if let minBool = buildDict["minify"] as? Bool {
                result.minify = minBool
            } else if let minStr = buildDict["minify"] as? String {
                result.minify = (minStr.lowercased() != "false")
            }
            if let targetStr = buildDict["target"] as? String {
                result.target = targetStr
            } else if let targetArr = buildDict["target"] as? [String], let first = targetArr.first {
                result.target = first
            }
            if let emptyOut = buildDict["emptyOutDir"] as? Bool {
                result.emptyOutDir = emptyOut
            }
            if let copyPub = buildDict["copyPublicDir"] as? Bool {
                result.copyPublicDir = copyPub
            }
            if let manifest = buildDict["manifest"] as? Bool {
                result.manifest = manifest
            }
            if let inlineLimit = buildDict["assetsInlineLimit"] as? Int {
                result.assetsInlineLimit = max(0, inlineLimit)
            }
            if let ssrStr = buildDict["ssr"] as? String, !ssrStr.isEmpty {
                result.ssrEntry = ssrStr
            }
            if let libDict = buildDict["lib"] as? [String: Any] {
                result.libEntry = libDict["entry"] as? String
                result.libName = libDict["name"] as? String
                if let fmts = libDict["formats"] as? [String] {
                    result.libFormats = fmts
                }
                result.libFileName = libDict["fileName"] as? String
            }
            if let rollupDict = buildDict["rollupOptions"] as? [String: Any] {
                if let inputStr = rollupDict["input"] as? String {
                    result.rollupInputs = [ProductionBuildInput(import: inputStr)]
                } else if let inputArr = rollupDict["input"] as? [String] {
                    result.rollupInputs = inputArr.map { ProductionBuildInput(import: $0) }
                } else if let inputMap = rollupDict["input"] as? [String: String] {
                    result.rollupInputs = inputMap.keys.sorted().map { ProductionBuildInput(name: $0, import: inputMap[$0]!) }
                }
                if let extStr = rollupDict["external"] as? String {
                    result.rollupExternal = [extStr]
                } else if let extArr = rollupDict["external"] as? [String] {
                    result.rollupExternal = extArr
                }
                if let outObj = rollupDict["output"] as? [String: Any] {
                    result.rollupFormat = outObj["format"] as? String
                    result.entryFileNames = outObj["entryFileNames"] as? String
                    result.chunkFileNames = outObj["chunkFileNames"] as? String
                    result.assetFileNames = outObj["assetFileNames"] as? String
                }
            }
        }

        return result
    }

    // MARK: - Plugin Hook Builder (CSS, ?raw, ?url, ?inline, Assets, SVG)

    private static func makeClientPluginHandler(
        projectRoot: String,
        outDir: String,
        assetsDir: String,
        base: String,
        minify: Bool,
        assetsInlineLimit: Int,
        aliases: [String: String],
        sandbox: SandboxPolicy,
        moduleCompiler: any JSModuleCompiling,
        tailwindHost: TailwindCompilerHost,
        collector: BuildAssetCollector,
        isSSR: Bool = false
    ) -> @Sendable (ProductionBundlerHookEvent) -> ProductionBundlerHookResponse? {
        return { event in
            switch event.hook {
            case "resolve_id":
                guard let specifier = event.specifier, !specifier.isEmpty else { return nil }
                let (cleanSpec, query) = splitQuery(specifier)
                let importerDir = event.importer.map { ($0 as NSString).deletingLastPathComponent } ?? projectRoot
                let aliased = applyAliasIfNeeded(cleanSpec, aliases: aliases)

                // Handle query-suffixed or asset/CSS imports explicitly so `?raw`/`?url`/`?inline`/`.css` resolve reliably
                let ext = (aliased as NSString).pathExtension.lowercased()
                let isAssetOrCSS = ext == "css" || staticAssetExtensions.contains(ext)
                let hasSpecialQuery = (query == "raw" || query == "url" || query == "inline")

                guard isAssetOrCSS || hasSpecialQuery else {
                    return nil
                }

                if aliased.hasPrefix(".") || aliased.hasPrefix("/") || aliases.keys.contains(where: { cleanSpec == $0 || cleanSpec.hasPrefix($0 + "/") }) {
                    guard case let .success(resolved) = sandbox.resolvePath(aliased, relativeTo: importerDir),
                          !TailwindCompilerHost.containsDeniedPathPattern(resolved),
                          FileManager.default.fileExists(atPath: resolved)
                    else {
                        return nil
                    }
                    let fullId = query.map { "\(resolved)?\($0)" } ?? resolved
                    return ProductionBundlerHookResponse(resolvedId: fullId)
                }
                return nil

            case "load":
                let rawID = event.rawId ?? event.id ?? ""
                let fullID = event.id ?? rawID
                let (_, query) = splitQuery(fullID)
                let cleanPath = splitQuery(rawID).path

                guard !cleanPath.isEmpty else { return nil }

                // Validate sandbox containment
                guard case let .success(safePath) = sandbox.resolvePath(cleanPath, relativeTo: projectRoot),
                      !TailwindCompilerHost.containsDeniedPathPattern(safePath)
                else {
                    return ProductionBundlerHookResponse(error: "sandbox error: access denied for '\(cleanPath)'")
                }

                if query == "raw" {
                    guard let text = try? String(contentsOfFile: safePath, encoding: .utf8),
                          let literal = jsonStringLiteral(text)
                    else {
                        return ProductionBundlerHookResponse(error: "Unable to read ?raw asset '\(safePath)'")
                    }
                    return ProductionBundlerHookResponse(code: "export default \(literal);", moduleType: "js")
                }

                if query == "inline" {
                    guard let data = FileManager.default.contents(atPath: safePath) else {
                        return ProductionBundlerHookResponse(error: "Unable to read ?inline asset '\(safePath)'")
                    }
                    let mime = mimeType(forPath: safePath)
                    let dataURI = "data:\(mime);base64,\(data.base64EncodedString())"
                    let literal = jsonStringLiteral(dataURI) ?? "\"\""
                    return ProductionBundlerHookResponse(code: "export default \(literal);", moduleType: "js")
                }

                let ext = (safePath as NSString).pathExtension.lowercased()
                if query == "url" {
                    return emitStaticAssetModule(
                        safePath: safePath,
                        outDir: outDir,
                        assetsDir: assetsDir,
                        base: base,
                        sandbox: sandbox,
                        collector: collector
                    )
                }

                if ext == "css" {
                    if isSSR {
                        return ProductionBundlerHookResponse(code: "export default \"\";", moduleType: "js")
                    }
                    switch compileAndEmitCSS(
                        cssPath: safePath,
                        projectRoot: projectRoot,
                        outDir: outDir,
                        assetsDir: assetsDir,
                        minify: minify,
                        sandbox: sandbox,
                        tailwindHost: tailwindHost,
                        collector: collector
                    ) {
                    case .success:
                        return ProductionBundlerHookResponse(code: "export default \"\";", moduleType: "js")
                    case let .failure(err):
                        return ProductionBundlerHookResponse(error: err.localizedDescription)
                    }
                }

                if staticAssetExtensions.contains(ext) {
                    guard let data = FileManager.default.contents(atPath: safePath) else {
                        return ProductionBundlerHookResponse(error: "Unable to read asset '\(safePath)'")
                    }
                    if data.count < assetsInlineLimit {
                        let mime = mimeType(forPath: safePath)
                        let dataURI = "data:\(mime);base64,\(data.base64EncodedString())"
                        let literal = jsonStringLiteral(dataURI) ?? "\"\""
                        return ProductionBundlerHookResponse(code: "export default \(literal);", moduleType: "js")
                    }
                    return emitStaticAssetModule(
                        safePath: safePath,
                        outDir: outDir,
                        assetsDir: assetsDir,
                        base: base,
                        sandbox: sandbox,
                        collector: collector
                    )
                }

                return nil

            default:
                return nil
            }
        }
    }

    private static func emitStaticAssetModule(
        safePath: String,
        outDir: String,
        assetsDir: String,
        base: String,
        sandbox: SandboxPolicy,
        collector: BuildAssetCollector
    ) -> ProductionBundlerHookResponse {
        guard let data = FileManager.default.contents(atPath: safePath) else {
            return ProductionBundlerHookResponse(error: "Unable to read asset '\(safePath)'")
        }
        let hash8 = sha256Hex8(data)
        let lastComp = (safePath as NSString).lastPathComponent
        let stem = (lastComp as NSString).deletingPathExtension
        let ext = (lastComp as NSString).pathExtension
        let fileName = ext.isEmpty ? "\(assetsDir)/\(stem)-\(hash8)" : "\(assetsDir)/\(stem)-\(hash8).\(ext)"
        let outSandbox = SandboxPolicy(sandboxRoot: outDir)
        guard case let .success(destPath) = outSandbox.resolvePath(fileName, relativeTo: outDir),
              case let .success(sandboxCheckedDest) = sandbox.resolvePath(destPath, relativeTo: outDir),
              sandboxCheckedDest == destPath,
              !TailwindCompilerHost.containsDeniedPathPattern(fileName),
              !TailwindCompilerHost.containsDeniedPathPattern(destPath)
        else {
            return ProductionBundlerHookResponse(error: "sandbox error: asset destination '\(fileName)' escapes outDir")
        }
        let destDir = (destPath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: destDir, withIntermediateDirectories: true)
            if collector.claimFile(fileName) {
                try data.write(to: URL(fileURLWithPath: destPath), options: .atomic)
                collector.recordAsset(sourcePath: safePath, fileName: fileName, contentSize: data.count)
            }
        } catch {
            return ProductionBundlerHookResponse(error: "Failed to emit asset '\(fileName)': \(error.localizedDescription)")
        }
        let publicURL = "\(base)\(fileName)"
        let literal = jsonStringLiteral(publicURL) ?? "\"\""
        return ProductionBundlerHookResponse(code: "export default \(literal);", moduleType: "js")
    }

    private static func compileAndEmitCSS(
        cssPath: String,
        projectRoot: String,
        outDir: String,
        assetsDir: String,
        minify: Bool,
        sandbox: SandboxPolicy,
        tailwindHost: TailwindCompilerHost,
        collector: BuildAssetCollector
    ) -> Result<String, ViteBuildError> {
        guard case let .success(safeCSS) = sandbox.resolvePath(cssPath, relativeTo: projectRoot),
              !TailwindCompilerHost.containsDeniedPathPattern(safeCSS)
        else {
            return .failure(.message("sandbox error: CSS path '\(cssPath)' escapes sandbox"))
        }

        let compiled = tailwindHost.compileStylesheet(
            entryCSSPath: safeCSS,
            projectRoot: projectRoot
        )
        var cssText: String
        if let err = compiled.error {
            // If Tailwind compiler JS assets are absent (e.g. SwiftPM unit tests without BunRuntime bundle)
            // and the CSS doesn't require Tailwind compilation or can be bundled directly, fall back cleanly.
            if err.contains("Missing compiler asset"),
               let rawCSS = try? String(contentsOfFile: safeCSS, encoding: .utf8)
            {
                cssText = inlineSimpleCSSImports(rawCSS, baseDir: (safeCSS as NSString).deletingLastPathComponent, sandbox: sandbox)
                collector.addWarning("Tailwind assets unavailable; emitted raw/inlined CSS for \((safeCSS as NSString).lastPathComponent).")
            } else {
                return .failure(.message(err))
            }
        } else {
            cssText = compiled.css
            for w in compiled.warnings {
                collector.addWarning(w)
            }
        }

        if minify {
            cssText = minifyCSS(cssText)
        }

        let data = Data(cssText.utf8)
        let hash8 = sha256Hex8(data)
        let stem = ((safeCSS as NSString).lastPathComponent as NSString).deletingPathExtension
        let fileName = "\(assetsDir)/\(stem.isEmpty ? "style" : stem)-\(hash8).css"
        let outSandbox = SandboxPolicy(sandboxRoot: outDir)
        guard case let .success(destPath) = outSandbox.resolvePath(fileName, relativeTo: outDir),
              case let .success(sandboxCheckedDest) = sandbox.resolvePath(destPath, relativeTo: outDir),
              sandboxCheckedDest == destPath,
              !TailwindCompilerHost.containsDeniedPathPattern(fileName),
              !TailwindCompilerHost.containsDeniedPathPattern(destPath)
        else {
            return .failure(.message("sandbox error: CSS destination '\(fileName)' escapes outDir"))
        }
        let destDir = (destPath as NSString).deletingLastPathComponent

        do {
            try FileManager.default.createDirectory(atPath: destDir, withIntermediateDirectories: true)
            if collector.claimFile(fileName) {
                try data.write(to: URL(fileURLWithPath: destPath), options: .atomic)
                collector.recordCSS(sourcePath: safeCSS, fileName: fileName, contentSize: data.count)
            }
            return .success(fileName)
        } catch {
            return .failure(.message("Failed to write CSS '\(fileName)': \(error.localizedDescription)"))
        }
    }

    // MARK: - Env, HTML, Manifest & Sandbox Helpers

    static func buildDefineMap(
        projectRoot: String,
        mode: String,
        base: String,
        isSSR: Bool,
        env: [String: String],
        configDefines: [String: String]
    ) -> [String: String] {
        let dotEnv = loadProductionDotEnv(rootPath: projectRoot, mode: mode, baseEnv: env)
        var defines = configDefines
        let nodeEnvValue = mode == "development" ? "development" : "production"
        defines["process.env.NODE_ENV"] = jsonStringLiteral(nodeEnvValue) ?? "\"production\""
        defines["import.meta.env.MODE"] = jsonStringLiteral(mode) ?? "\"production\""
        defines["import.meta.env.PROD"] = (mode != "development") ? "true" : "false"
        defines["import.meta.env.DEV"] = (mode == "development") ? "true" : "false"
        defines["import.meta.env.BASE_URL"] = jsonStringLiteral(base) ?? "\"/\""
        defines["import.meta.env.SSR"] = isSSR ? "true" : "false"

        for (k, v) in dotEnv.browserDefines {
            defines[k] = v
        }
        return defines
    }

    static func loadProductionDotEnv(
        rootPath: String,
        mode: String,
        baseEnv: [String: String]
    ) -> (serverEnv: [String: String], browserDefines: [String: String]) {
        let orderedFiles = [
            ".env",
            ".env.local",
            ".env.\(mode)",
            ".env.\(mode).local",
        ]
        var merged: [String: String] = [:]
        for fname in orderedFiles {
            let filePath = (rootPath as NSString).appendingPathComponent(fname)
            guard let contents = try? String(contentsOfFile: filePath, encoding: .utf8) else { continue }
            for line in contents.components(separatedBy: .newlines) {
                var trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                if trimmed.hasPrefix("export ") {
                    trimmed = String(trimmed.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
                }
                guard let eq = trimmed.firstIndex(of: "=") else { continue }
                let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
                guard !key.isEmpty else { continue }
                var val = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                if val.count >= 2 && ((val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'"))) {
                    val = String(val.dropFirst().dropLast())
                }
                merged[key] = val
            }
        }
        for (k, v) in baseEnv {
            merged[k] = v
        }
        var browserDefines: [String: String] = [:]
        for (k, v) in merged where k.hasPrefix("VITE_") {
            if let literal = jsonStringLiteral(v) {
                browserDefines["import.meta.env.\(k)"] = literal
            }
        }
        return (merged, browserDefines)
    }

    static func resolveOutDirSafely(
        _ rawOutDir: String,
        cwd: String,
        sandbox: SandboxPolicy
    ) -> Result<String, ViteBuildError> {
        let trimmed = rawOutDir.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.message("sandbox error: outDir must not be empty"))
        }
        switch sandbox.resolvePath(trimmed, relativeTo: cwd) {
        case let .failure(err):
            return .failure(.message(err.localizedDescription))
        case let .success(resolved):
            if TailwindCompilerHost.containsDeniedPathPattern(resolved) {
                return .failure(.message("sandbox error: outDir '\(trimmed)' targets a protected path"))
            }
            if resolved == sandbox.resolvedRoot {
                return .failure(.message("sandbox error: refusing to use sandboxRoot itself as outDir"))
            }
            let normalizedCwd = (try? SandboxPolicy.normalize(cwd)) ?? cwd
            if resolved == normalizedCwd || normalizedCwd.hasPrefix(resolved + "/") {
                return .failure(.message("sandbox error: refusing to use project root or its ancestor '\(trimmed)' as outDir"))
            }
            return .success(resolved)
        }
    }

    private static func cleanDirectoryContents(
        atPath safeOutDir: String,
        cwd: String,
        sandbox: SandboxPolicy
    ) -> String? {
        let normalizedCwd = (try? SandboxPolicy.normalize(cwd)) ?? cwd
        if safeOutDir == sandbox.resolvedRoot
            || safeOutDir == normalizedCwd
            || normalizedCwd.hasPrefix(safeOutDir + "/")
            || TailwindCompilerHost.containsDeniedPathPattern(safeOutDir)
        {
            return "sandbox error: refusing to clean protected directory '\(safeOutDir)'"
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: safeOutDir, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        guard let children = try? fm.contentsOfDirectory(atPath: safeOutDir) else {
            return nil
        }
        for child in children {
            let childPath = (safeOutDir as NSString).appendingPathComponent(child)
            if TailwindCompilerHost.containsDeniedPathPattern(childPath) {
                continue
            }
            try? fm.removeItem(atPath: childPath)
        }
        return nil
    }

    private static func copyPublicDir(
        publicDir rawPublic: String,
        cwd: String,
        outDir safeOutDir: String,
        sandbox: SandboxPolicy
    ) -> Result<[String], ViteBuildError> {
        let safePublic: String
        switch sandbox.resolvePath(rawPublic, relativeTo: cwd) {
        case let .success(p):
            safePublic = p
        case let .failure(err):
            return .failure(.message(err.localizedDescription))
        }

        if TailwindCompilerHost.containsDeniedPathPattern(safePublic) {
            return .failure(.message("sandbox error: publicDir '\(rawPublic)' targets a protected path"))
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: safePublic, isDirectory: &isDir), isDir.boolValue else {
            return .success([])
        }

        guard let enumerator = fm.enumerator(atPath: safePublic) else {
            return .success([])
        }
        let publicSandbox = SandboxPolicy(sandboxRoot: safePublic)
        let outSandbox = SandboxPolicy(sandboxRoot: safeOutDir)
        var copied: [String] = []
        while let rel = enumerator.nextObject() as? String {
            let lastName = (rel as NSString).lastPathComponent
            if lastName == ".DS_Store" || TailwindCompilerHost.containsDeniedPathPattern(rel) {
                enumerator.skipDescendants()
                continue
            }
            guard case let .success(canonSrc) = publicSandbox.resolvePath(rel, relativeTo: safePublic),
                  case let .success(sandboxSrc) = sandbox.resolvePath(canonSrc, relativeTo: safePublic),
                  sandboxSrc == canonSrc,
                  !TailwindCompilerHost.containsDeniedPathPattern(canonSrc)
            else {
                return .failure(.message("sandbox error: publicDir entry '\(rel)' escapes publicDir"))
            }
            guard case let .success(dstPath) = outSandbox.resolvePath(rel, relativeTo: safeOutDir),
                  case let .success(sandboxDst) = sandbox.resolvePath(dstPath, relativeTo: safeOutDir),
                  sandboxDst == dstPath,
                  !TailwindCompilerHost.containsDeniedPathPattern(dstPath)
            else {
                return .failure(.message("sandbox error: publicDir destination '\(rel)' escapes outDir"))
            }
            var itemIsDir: ObjCBool = false
            guard fm.fileExists(atPath: canonSrc, isDirectory: &itemIsDir) else { continue }
            if itemIsDir.boolValue {
                try? fm.createDirectory(atPath: dstPath, withIntermediateDirectories: true)
            } else {
                let parent = (dstPath as NSString).deletingLastPathComponent
                try? fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
                if fm.fileExists(atPath: dstPath) {
                    try? fm.removeItem(atPath: dstPath)
                }
                do {
                    try fm.copyItem(atPath: canonSrc, toPath: dstPath)
                    copied.append(rel)
                } catch {
                    return .failure(.message("Failed to copy public asset '\(rel)': \(error.localizedDescription)"))
                }
            }
        }
        return .success(copied)
    }

    static func parseHTMLReferences(_ html: String) -> (moduleScripts: [String], stylesheets: [String]) {
        var scripts: [String] = []
        var styles: [String] = []

        let scriptMatches = scriptTagRegex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        for match in scriptMatches {
            guard let tagRange = Range(match.range, in: html) else { continue }
            let tag = String(html[tagRange])
            if extractAttr("type", from: tag)?.lowercased() == "module" {
                if let src = extractAttr("src", from: tag), !isRemoteURL(src) {
                    scripts.append(src)
                }
            }
        }

        let linkMatches = linkTagRegex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        for match in linkMatches {
            guard let tagRange = Range(match.range, in: html) else { continue }
            let tag = String(html[tagRange])
            let rel = extractAttr("rel", from: tag)?.lowercased()
            if rel == "stylesheet", let href = extractAttr("href", from: tag), !isRemoteURL(href) {
                styles.append(href)
            }
        }

        return (scripts, styles)
    }

    static func rewriteIndexHTML(
        _ html: String,
        base: String,
        outputs: [ProductionBuildOutputItem],
        cssFiles: [String]
    ) -> String {
        var updated = html

        // Remove original local <script type="module" src="..."> and local <link rel="stylesheet" href="...">
        updated = removeMatchingLocalTags(in: updated, regex: scriptTagRegex) { tag in
            guard extractAttr("type", from: tag)?.lowercased() == "module" else { return false }
            guard let src = extractAttr("src", from: tag), !isRemoteURL(src) else { return false }
            return true
        }
        updated = removeMatchingLocalTags(in: updated, regex: linkTagRegex) { tag in
            guard extractAttr("rel", from: tag)?.lowercased() == "stylesheet",
                  let href = extractAttr("href", from: tag),
                  !isRemoteURL(href)
            else {
                return false
            }
            return true
        }

        let entryChunks = outputs.filter { $0.kind == "chunk" && $0.isEntry }
        let preloadChunks = Array(Set(entryChunks.flatMap(\.imports))).sorted()

        var headTags: [String] = []
        for entry in entryChunks {
            headTags.append("    <script type=\"module\" crossorigin src=\"\(base)\(entry.fileName)\"></script>")
        }
        for imp in preloadChunks {
            headTags.append("    <link rel=\"modulepreload\" crossorigin href=\"\(base)\(imp)\">")
        }
        for css in cssFiles {
            headTags.append("    <link rel=\"stylesheet\" crossorigin href=\"\(base)\(css)\">")
        }

        guard !headTags.isEmpty else { return updated }
        let injection = headTags.joined(separator: "\n") + "\n"
        if let range = updated.range(of: "</head>", options: .caseInsensitive) {
            updated.insert(contentsOf: injection, at: range.lowerBound)
        } else {
            updated.append("\n" + injection)
        }
        return updated
    }

    private static func writeViteManifest(
        outDir: String,
        cwd: String,
        inputs: [ProductionBuildInput],
        outputs: [ProductionBuildOutputItem],
        cssEntries: [(sourcePath: String, fileName: String, contentSize: Int)],
        assetEntries: [(sourcePath: String, fileName: String, contentSize: Int)]
    ) -> String? {
        var manifest: [String: [String: Any]] = [:]
        let cssNames = cssEntries.map(\.fileName)

        let entryOutputs = outputs.filter { $0.kind == "chunk" && $0.isEntry }
        for (idx, chunk) in entryOutputs.enumerated() {
            let srcPath = idx < inputs.count ? relativePath(inputs[idx].import, to: cwd) : chunk.fileName
            var entry: [String: Any] = [
                "file": chunk.fileName,
                "src": srcPath,
                "isEntry": true,
            ]
            if !chunk.imports.isEmpty {
                entry["imports"] = chunk.imports
            }
            if !chunk.dynamicImports.isEmpty {
                entry["dynamicImports"] = chunk.dynamicImports
            }
            if !cssNames.isEmpty {
                entry["css"] = cssNames
            }
            manifest[srcPath] = entry
        }

        for chunk in outputs where chunk.kind == "chunk" && !chunk.isEntry {
            var entry: [String: Any] = [
                "file": chunk.fileName,
                "isDynamicEntry": chunk.isDynamicEntry,
            ]
            if !chunk.imports.isEmpty {
                entry["imports"] = chunk.imports
            }
            manifest[chunk.fileName] = entry
        }

        for css in cssEntries {
            let rel = relativePath(css.sourcePath, to: cwd)
            manifest[rel] = [
                "file": css.fileName,
                "src": rel,
            ]
        }

        for asset in assetEntries {
            let rel = relativePath(asset.sourcePath, to: cwd)
            manifest[rel] = [
                "file": asset.fileName,
                "src": rel,
            ]
        }

        let manifestDir = (outDir as NSString).appendingPathComponent(".vite")
        let manifestPath = (manifestDir as NSString).appendingPathComponent("manifest.json")
        do {
            try FileManager.default.createDirectory(atPath: manifestDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: URL(fileURLWithPath: manifestPath), options: .atomic)
            return nil
        } catch {
            return "vite build: failed to write .vite/manifest.json: \(error.localizedDescription)"
        }
    }

    // MARK: - CLI Flag Parsers

    private static func parseViteCLIFlags(_ args: [String]) -> ViteCLIFlags {
        var flags = ViteCLIFlags()
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if idx == 0 && arg.lowercased() == "build" {
                idx += 1
                continue
            }
            if arg == "--ssr", idx + 1 < args.count, !args[idx + 1].hasPrefix("-") {
                flags.ssrEntry = args[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--ssr=") {
                flags.ssrEntry = String(arg.dropFirst("--ssr=".count))
                idx += 1
                continue
            }
            if (arg == "--outDir" || arg == "--outdir"), idx + 1 < args.count {
                flags.outDir = args[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--outDir=") || arg.hasPrefix("--outdir=") {
                flags.outDir = String(arg.split(separator: "=", maxSplits: 1).dropFirst().first ?? "")
                idx += 1
                continue
            }
            if arg == "--assetsDir", idx + 1 < args.count {
                flags.assetsDir = args[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--assetsDir=") {
                flags.assetsDir = String(arg.dropFirst("--assetsDir=".count))
                idx += 1
                continue
            }
            if (arg == "--mode" || arg == "-m"), idx + 1 < args.count {
                flags.mode = args[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--mode=") {
                flags.mode = String(arg.dropFirst("--mode=".count))
                idx += 1
                continue
            }
            if arg == "--base", idx + 1 < args.count {
                flags.base = args[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--base=") {
                flags.base = String(arg.dropFirst("--base=".count))
                idx += 1
                continue
            }
            if (arg == "--config" || arg == "-c"), idx + 1 < args.count {
                flags.configPath = args[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--config=") {
                flags.configPath = String(arg.dropFirst("--config=".count))
                idx += 1
                continue
            }
            if arg == "--sourcemap" {
                if idx + 1 < args.count, !args[idx + 1].hasPrefix("-") {
                    flags.sourcemap = args[idx + 1]
                    idx += 2
                } else {
                    flags.sourcemap = "linked"
                    idx += 1
                }
                continue
            }
            if arg.hasPrefix("--sourcemap=") {
                flags.sourcemap = String(arg.dropFirst("--sourcemap=".count))
                idx += 1
                continue
            }
            if arg == "--minify" {
                if idx + 1 < args.count, !args[idx + 1].hasPrefix("-") {
                    flags.minify = args[idx + 1].lowercased() != "false"
                    idx += 2
                } else {
                    flags.minify = true
                    idx += 1
                }
                continue
            }
            if arg == "--no-minify" {
                flags.minify = false
                idx += 1
                continue
            }
            if arg == "--manifest" {
                flags.manifest = true
                idx += 1
                continue
            }
            if arg == "--emptyOutDir" {
                flags.emptyOutDir = true
                idx += 1
                continue
            }
            if arg == "--no-emptyOutDir" {
                flags.emptyOutDir = false
                idx += 1
                continue
            }
            if arg == "--no-copyPublicDir" {
                flags.copyPublicDir = false
                idx += 1
                continue
            }
            idx += 1
        }
        return flags
    }

    private static func parseDirectBundlerFlags(tool: String, args: [String]) -> DirectBundlerFlags {
        var flags = DirectBundlerFlags()
        var idx = 0
        while idx < args.count {
            let arg = args[idx]
            if (arg == "--outdir" || arg == "--outDir" || arg == "--dir"), idx + 1 < args.count {
                flags.outDir = args[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--outdir=") || arg.hasPrefix("--outDir=") || arg.hasPrefix("--dir=") {
                flags.outDir = String(arg.split(separator: "=", maxSplits: 1).dropFirst().first ?? "")
                idx += 1
                continue
            }
            if (arg == "--outfile" || arg == "--file" || arg == "-o"), idx + 1 < args.count {
                if tool == "rollup" && arg == "-o" {
                    // In Rollup, `-o` is `--file` if it ends in .js/.mjs/.cjs, or `--dir` otherwise
                    let val = args[idx + 1]
                    if val.hasSuffix(".js") || val.hasSuffix(".mjs") || val.hasSuffix(".cjs") {
                        flags.outFile = val
                    } else {
                        flags.outDir = val
                    }
                } else {
                    flags.outFile = args[idx + 1]
                }
                idx += 2
                continue
            }
            if arg.hasPrefix("--outfile=") || arg.hasPrefix("--file=") {
                flags.outFile = String(arg.split(separator: "=", maxSplits: 1).dropFirst().first ?? "")
                idx += 1
                continue
            }
            if (arg == "--input" || arg == "-i"), idx + 1 < args.count {
                flags.inputs.append(args[idx + 1])
                idx += 2
                continue
            }
            if arg.hasPrefix("--input=") {
                flags.inputs.append(String(arg.dropFirst("--input=".count)))
                idx += 1
                continue
            }
            if (arg == "--target" || arg == "--platform" || arg == "-p"), idx + 1 < args.count {
                flags.target = args[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--target=") || arg.hasPrefix("--platform=") {
                flags.target = String(arg.split(separator: "=", maxSplits: 1).dropFirst().first ?? "")
                idx += 1
                continue
            }
            if (arg == "--format" || arg == "-f"), idx + 1 < args.count {
                flags.format = args[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--format=") {
                flags.format = String(arg.dropFirst("--format=".count))
                idx += 1
                continue
            }
            if arg == "--splitting" {
                flags.splitting = true
                idx += 1
                continue
            }
            if arg == "--no-splitting" {
                flags.splitting = false
                idx += 1
                continue
            }
            if arg == "--minify" || arg == "-m" {
                flags.minify = true
                idx += 1
                continue
            }
            if arg == "--no-minify" {
                flags.minify = false
                idx += 1
                continue
            }
            if arg == "--production" {
                flags.minify = true
                flags.defines["process.env.NODE_ENV"] = "\"production\""
                idx += 1
                continue
            }
            if arg == "--sourcemap" || arg == "-s" {
                if idx + 1 < args.count, !args[idx + 1].hasPrefix("-"),
                   ["linked", "inline", "hidden", "file", "true", "false", "external"].contains(args[idx + 1].lowercased())
                {
                    let sm = args[idx + 1].lowercased()
                    flags.sourcemap = sm == "external" ? "hidden" : sm
                    idx += 2
                } else {
                    flags.sourcemap = "linked"
                    idx += 1
                }
                continue
            }
            if arg.hasPrefix("--sourcemap=") {
                let sm = String(arg.dropFirst("--sourcemap=".count)).lowercased()
                flags.sourcemap = sm == "external" ? "hidden" : sm
                idx += 1
                continue
            }
            if (arg == "--external" || arg == "-e"), idx + 1 < args.count {
                flags.externals.append(contentsOf: args[idx + 1].split(separator: ",").map(String.init))
                idx += 2
                continue
            }
            if arg.hasPrefix("--external=") {
                let val = String(arg.dropFirst("--external=".count))
                flags.externals.append(contentsOf: val.split(separator: ",").map(String.init))
                idx += 1
                continue
            }
            if (arg == "--define") || (arg == "-d" && tool != "rolldown"), idx + 1 < args.count {
                if let eq = args[idx + 1].firstIndex(of: "=") {
                    let k = String(args[idx + 1][..<eq])
                    let v = String(args[idx + 1][args[idx + 1].index(after: eq)...])
                    flags.defines[k] = v
                }
                idx += 2
                continue
            }
            if arg == "-d" && tool == "rolldown", idx + 1 < args.count {
                flags.outDir = args[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--define=") {
                let pair = String(arg.dropFirst("--define=".count))
                if let eq = pair.firstIndex(of: "=") {
                    let k = String(pair[..<eq])
                    let v = String(pair[pair.index(after: eq)...])
                    flags.defines[k] = v
                }
                idx += 1
                continue
            }
            if arg == "--entry-file-names", idx + 1 < args.count {
                flags.entryFileNames = args[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--entry-file-names=") {
                flags.entryFileNames = String(arg.dropFirst("--entry-file-names=".count))
                idx += 1
                continue
            }
            if arg == "--chunk-file-names", idx + 1 < args.count {
                flags.chunkFileNames = args[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--chunk-file-names=") {
                flags.chunkFileNames = String(arg.dropFirst("--chunk-file-names=".count))
                idx += 1
                continue
            }
            if arg == "--asset-file-names", idx + 1 < args.count {
                flags.assetFileNames = args[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--asset-file-names=") {
                flags.assetFileNames = String(arg.dropFirst("--asset-file-names=".count))
                idx += 1
                continue
            }
            if (arg == "--name" || arg == "-n"), idx + 1 < args.count {
                flags.globalName = args[idx + 1]
                idx += 2
                continue
            }
            if arg.hasPrefix("--name=") {
                flags.globalName = String(arg.dropFirst("--name=".count))
                idx += 1
                continue
            }
            if !arg.hasPrefix("-") {
                flags.inputs.append(arg)
            }
            idx += 1
        }
        return flags
    }

    // MARK: - Small Pure Utilities

    static func sanitizeMode(_ rawMode: String) -> Result<String, ViteBuildError> {
        let trimmed = rawMode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0"),
              !trimmed.contains("..")
        else {
            return .failure(.message("sandbox error: invalid --mode '\(rawMode)'"))
        }
        return .success(trimmed)
    }

    static func validateRelativeOutputSubpath(_ raw: String, label: String) -> Result<String, ViteBuildError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.message("sandbox error: \(label) must not be empty"))
        }
        guard !trimmed.contains("\0"),
              !trimmed.contains("\\"),
              !trimmed.hasPrefix("/")
        else {
            return .failure(.message("sandbox error: \(label) '\(raw)' must be a relative path inside outDir"))
        }
        let segments = trimmed.split(separator: "/").map(String.init)
        guard !segments.contains(".."),
              !TailwindCompilerHost.containsDeniedPathPattern(trimmed)
        else {
            return .failure(.message("sandbox error: \(label) '\(raw)' cannot escape outDir or target protected paths"))
        }
        return .success(trimLeadingTrailingSlashes(trimmed))
    }

    static func minifyCSS(_ css: String) -> String {
        // Strip /* ... */ comments outside quoted strings and preserve string literals verbatim via tokens.
        let chars = Array(css)
        let n = chars.count
        var tokenized = ""
        tokenized.reserveCapacity(n)
        var preservedStrings: [String] = []
        var i = 0

        while i < n {
            let c = chars[i]
            if c == "\"" || c == "'" {
                let quote = c
                var literal = String(quote)
                i += 1
                while i < n {
                    let ch = chars[i]
                    literal.append(ch)
                    if ch == "\\" && i + 1 < n {
                        i += 1
                        literal.append(chars[i])
                    } else if ch == quote {
                        i += 1
                        break
                    }
                    i += 1
                }
                let token = "\u{0001}VACSS_\(preservedStrings.count)\u{0002}"
                preservedStrings.append(literal)
                tokenized.append(token)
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
            tokenized.append(c)
            i += 1
        }

        let collapsed = tokenized
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: " { ", with: "{")
            .replacingOccurrences(of: "{ ", with: "{")
            .replacingOccurrences(of: " {", with: "{")
            .replacingOccurrences(of: " } ", with: "}")
            .replacingOccurrences(of: "} ", with: "}")
            .replacingOccurrences(of: " }", with: "}")
            .replacingOccurrences(of: "; }", with: "}")
            .replacingOccurrences(of: "; ", with: ";")
            .replacingOccurrences(of: ": ", with: ":")
            .replacingOccurrences(of: ", ", with: ",")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var restored = collapsed
        for (idx, literal) in preservedStrings.enumerated() {
            restored = restored.replacingOccurrences(of: "\u{0001}VACSS_\(idx)\u{0002}", with: literal)
        }
        return restored
    }

    private static func inlineSimpleCSSImports(_ css: String, baseDir: String, sandbox: SandboxPolicy, depth: Int = 0) -> String {
        guard depth < 8 else { return css }
        let lines = css.components(separatedBy: .newlines)
        var out: [String] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("@import ") {
                if let qStart = trimmed.firstIndex(where: { $0 == "\"" || $0 == "'" }),
                   let qEnd = trimmed[trimmed.index(after: qStart)...].firstIndex(of: trimmed[qStart])
                {
                    let spec = String(trimmed[trimmed.index(after: qStart)..<qEnd])
                    if spec.hasPrefix(".") || spec.hasPrefix("/") {
                        if case let .success(safePath) = sandbox.resolvePath(spec, relativeTo: baseDir),
                           !TailwindCompilerHost.containsDeniedPathPattern(safePath),
                           let imported = try? String(contentsOfFile: safePath, encoding: .utf8)
                        {
                            out.append(inlineSimpleCSSImports(imported, baseDir: (safePath as NSString).deletingLastPathComponent, sandbox: sandbox, depth: depth + 1))
                            continue
                        }
                    }
                }
            }
            out.append(line)
        }
        return out.joined(separator: "\n")
    }

    private static func readPackageDependencyNames(cwd: String) -> [String] {
        let pkgPath = (cwd as NSString).appendingPathComponent("package.json")
        guard let data = FileManager.default.contents(atPath: pkgPath),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return []
        }
        var names = Set<String>()
        for key in ["dependencies", "peerDependencies", "optionalDependencies"] {
            if let deps = json[key] as? [String: Any] {
                for name in deps.keys {
                    names.insert(name)
                }
            }
        }
        return names.sorted()
    }

    private static func readPackageType(cwd: String) -> String? {
        let pkgPath = (cwd as NSString).appendingPathComponent("package.json")
        guard let data = FileManager.default.contents(atPath: pkgPath),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return json["type"] as? String
    }

    private static func resolveAliasTarget(_ target: String, cwd: String, sandbox: SandboxPolicy) -> String {
        if target.hasPrefix(".") || target.hasPrefix("/") {
            if case let .success(safe) = sandbox.resolvePath(target, relativeTo: cwd) {
                return safe
            }
        }
        return target
    }

    private static func applyAliasIfNeeded(_ spec: String, aliases: [String: String]) -> String {
        for (find, replacement) in aliases {
            if spec == find {
                return replacement
            }
            if spec.hasPrefix(find + "/") {
                let suffix = String(spec.dropFirst(find.count))
                return replacement + suffix
            }
        }
        return spec
    }

    private static func resolveHTMLReferencePath(_ rawRef: String, cwd: String, sandbox: SandboxPolicy) -> String? {
        let clean = splitQuery(rawRef).path
        let trimmed = clean.hasPrefix("/") ? String(clean.dropFirst()) : clean
        guard !trimmed.isEmpty,
              case let .success(resolved) = sandbox.resolvePath(trimmed, relativeTo: cwd),
              !TailwindCompilerHost.containsDeniedPathPattern(resolved),
              FileManager.default.fileExists(atPath: resolved)
        else {
            return nil
        }
        return resolved
    }

    private static func splitQuery(_ input: String) -> (path: String, query: String?) {
        guard let qIdx = input.firstIndex(of: "?") else {
            return (input, nil)
        }
        let path = String(input[..<qIdx])
        let query = String(input[input.index(after: qIdx)...])
        return (path, query.isEmpty ? nil : query)
    }

    private static func normalizeBaseURL(_ base: String) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "/" { return "/" }
        if trimmed == "./" { return "./" }
        var out = trimmed
        if !out.hasSuffix("/") { out += "/" }
        return out
    }

    private static func trimLeadingTrailingSlashes(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func relativePath(_ absPath: String, to cwd: String) -> String {
        let prefix = cwd.hasSuffix("/") ? cwd : cwd + "/"
        if absPath.hasPrefix(prefix) {
            return String(absPath.dropFirst(prefix.count))
        }
        return absPath
    }

    private static func sha256Hex8(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    private static func mimeType(forPath path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "svg": return "image/svg+xml"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "ico": return "image/x-icon"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "wasm": return "application/wasm"
        default: return "application/octet-stream"
        }
    }

    private static func jsonStringLiteral(_ value: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes]),
              let arrStr = String(data: data, encoding: .utf8),
              arrStr.count >= 2
        else {
            return nil
        }
        return String(arrStr.dropFirst().dropLast())
    }

    private static func jsonEncodeDefineValue(_ value: Any) -> String? {
        if let str = value as? String {
            return str
        }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "true" : "false"
            }
            return num.stringValue
        }
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes]),
           let s = String(data: data, encoding: .utf8)
        {
            return s
        }
        return nil
    }

    private static func isRemoteURL(_ ref: String) -> Bool {
        let lower = ref.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("//") || lower.hasPrefix("data:")
    }

    private static func extractAttr(_ attr: String, from tag: String) -> String? {
        let pattern = #"\b"# + NSRegularExpression.escapedPattern(for: attr) + #"\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag))
        else {
            return nil
        }
        for group in 1...3 {
            let r = match.range(at: group)
            if r.location != NSNotFound, let swiftRange = Range(r, in: tag) {
                return String(tag[swiftRange])
            }
        }
        return nil
    }

    private static func removeMatchingLocalTags(
        in html: String,
        regex: NSRegularExpression,
        predicate: (String) -> Bool
    ) -> String {
        let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
        var out = html
        for match in matches.reversed() {
            guard let range = Range(match.range, in: out) else { continue }
            let tag = String(out[range])
            if predicate(tag) {
                out.removeSubrange(range)
            }
        }
        return out
    }

    private static let scriptTagRegex = try! NSRegularExpression(
        pattern: #"<script\b[^>]*>[\s\S]*?</script>"#,
        options: [.caseInsensitive]
    )

    private static let linkTagRegex = try! NSRegularExpression(
        pattern: #"<link\b[^>]*>"#,
        options: [.caseInsensitive]
    )
}
