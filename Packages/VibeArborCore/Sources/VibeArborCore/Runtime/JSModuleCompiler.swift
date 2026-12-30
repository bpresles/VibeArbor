import Foundation
import VibeArborContracts

/// Compiles, checks, resolves, and prebundles JS/TS/JSX/SVG modules (backed by `VibeArborRuntimeFFI` in `BunRuntimeWorker`).
public protocol JSModuleCompiling: Sendable {
    func transform(
        source: String,
        filename: String,
        mode: JSTransformMode,
        jsxRuntime: String?,
        defineJSON: String?
    ) -> JSTransformOutput

    func transformModuleEx(
        source: String,
        filename: String,
        mode: JSTransformMode,
        hoistMocks: Bool,
        jsxRuntime: String?,
        defineJSON: String?
    ) -> JSTransformOutput

    func resolve(
        specifier: String,
        fromFile: String,
        options: JSResolveOptions
    ) -> String?

    func prebundleDeps(options: PrebundleOptions) -> PrebundleReport
}

public extension JSModuleCompiling {
    func transform(
        source: String,
        filename: String,
        mode: JSTransformMode
    ) -> JSTransformOutput {
        transform(source: source, filename: filename, mode: mode, jsxRuntime: nil, defineJSON: nil)
    }

    func transformModuleEx(
        source: String,
        filename: String,
        mode: JSTransformMode,
        hoistMocks: Bool,
        jsxRuntime: String?,
        defineJSON: String?
    ) -> JSTransformOutput {
        transform(
            source: source,
            filename: filename,
            mode: mode,
            jsxRuntime: jsxRuntime,
            defineJSON: defineJSON
        )
    }
}

/// Scans project source files for Tailwind CSS utility candidates (backed by `VibeArborRuntimeFFI` in `BunRuntimeWorker`).
public protocol TailwindCandidateScanning: Sendable {
    func scanCandidates(rootPath: String, changedPaths: [String]) -> [String]
}

/// Extracts npm `.tgz` tarballs while enforcing path traversal, symlink, zip-bomb, and App Store Guideline 2.5.2 binary checks.
public protocol PackageArchiveExtracting: Sendable {
    func extractNpmTarball(tgzPath: String, destDir: String, isOptional: Bool) -> ArchiveExtractResult
    func extractNpmTarballAsync(tgzPath: String, destDir: String, isOptional: Bool) async -> ArchiveExtractResult
}

public extension PackageArchiveExtracting {
    func extractNpmTarballAsync(tgzPath: String, destDir: String, isOptional: Bool) async -> ArchiveExtractResult {
        extractNpmTarball(tgzPath: tgzPath, destDir: destDir, isOptional: isOptional)
    }
}

/// Production JS/TS/JSX/CSS bundler and minifier (backed by `VibeArborRuntimeFullFFI` in `VibeArborApp`).
public protocol ProductionBundling: Sendable {
    func buildBundle(
        config: ProductionBuildConfig,
        pluginHandler: (@Sendable (ProductionBundlerHookEvent) -> ProductionBundlerHookResponse?)?
    ) -> ProductionBuildReport

    func minifyModule(
        source: String,
        filename: String,
        optionsJSON: String
    ) -> JSTransformOutput
}

/// Safe pure-Swift fallback compiler used on macOS unit tests or when `VibeArborRuntimeFFI` is not linked.
public struct NoOpJSModuleCompiler: JSModuleCompiling, ProductionBundling {
    public init() {}

    public func transform(
        source: String,
        filename: String,
        mode: JSTransformMode,
        jsxRuntime: String?,
        defineJSON: String?
    ) -> JSTransformOutput {
        switch mode {
        case .check:
            return JSTransformOutput(exitCode: 0, code: "")
        case .browserESM, .workerCJS:
            return JSTransformOutput(
                exitCode: 0,
                code: FallbackScriptTransformer.transformToWorkerCJS(source: source, filename: filename)
            )
        case .svgr:
            return JSTransformOutput(
                exitCode: 1,
                code: "",
                error: "SVGR compilation requires VibeArborRuntimeFFI."
            )
        }
    }

    public func transformModuleEx(
        source: String,
        filename: String,
        mode: JSTransformMode,
        hoistMocks: Bool,
        jsxRuntime: String?,
        defineJSON: String?
    ) -> JSTransformOutput {
        if hoistMocks {
            switch mode {
            case .workerCJS:
                return TestMockHoister.hoistAndTransformToWorkerCJS(source: source, filename: filename)
            case .browserESM:
                return TestMockHoister.hoistESMOnly(source: source)
            case .check, .svgr:
                break
            }
        }
        return transform(
            source: source,
            filename: filename,
            mode: mode,
            jsxRuntime: jsxRuntime,
            defineJSON: defineJSON
        )
    }

    public func resolve(
        specifier: String,
        fromFile: String,
        options: JSResolveOptions
    ) -> String? {
        nil
    }

    public func prebundleDeps(options: PrebundleOptions) -> PrebundleReport {
        PrebundleReport(
            exitCode: 1,
            error: "Dependency prebundling requires VibeArborRuntimeFFI."
        )
    }

    public func buildBundle(
        config: ProductionBuildConfig,
        pluginHandler: (@Sendable (ProductionBundlerHookEvent) -> ProductionBundlerHookResponse?)?
    ) -> ProductionBuildReport {
        _ = config
        _ = pluginHandler
        return ProductionBuildReport(
            exitCode: 1,
            error: "Production bundling requires VibeArborRuntimeFullFFI."
        )
    }

    public func minifyModule(
        source: String,
        filename: String,
        optionsJSON: String
    ) -> JSTransformOutput {
        _ = source
        _ = filename
        _ = optionsJSON
        return JSTransformOutput(
            exitCode: 1,
            code: "",
            error: "Module minification requires VibeArborRuntimeFullFFI."
        )
    }
}

/// Pure-Swift no-op Tailwind candidate scanner used when `VibeArborRuntimeFFI` is not linked.
public struct NoOpTailwindCandidateScanner: TailwindCandidateScanning {
    public init() {}

    public func scanCandidates(rootPath: String, changedPaths: [String]) -> [String] {
        []
    }
}

/// Pure-Swift fallback archive extractor reporting unavailability when `VibeArborRuntimeFFI` is not linked.
public struct NoOpPackageArchiveExtractor: PackageArchiveExtracting {
    public init() {}

    public func extractNpmTarball(tgzPath: String, destDir: String, isOptional: Bool) -> ArchiveExtractResult {
        ArchiveExtractResult(
            status: "error",
            reason: "Tarball extraction requires VibeArborRuntimeFFI (inject a PackageArchiveExtracting implementation)."
        )
    }
}
