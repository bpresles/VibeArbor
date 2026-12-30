import Foundation
import VibeArborContracts

/// Outcome of resolving `package.json` dependencies against iPadOS runtime compatibility rules.
public struct BunShimResolutionResult: Codable, Sendable, Equatable {
    public let resolvedPackages: [String: String]
    public let rewrites: [BunShimRewrite]
    public let blockedNativePackages: [String]
    public let warnings: [String]

    public init(
        resolvedPackages: [String: String],
        rewrites: [BunShimRewrite],
        blockedNativePackages: [String],
        warnings: [String]
    ) {
        self.resolvedPackages = resolvedPackages
        self.rewrites = rewrites
        self.blockedNativePackages = blockedNativePackages
        self.warnings = warnings
    }
}

/// Resolves native Node/Bun packages to iPadOS-compatible WASM/built-in shims and blocks `.node` addons.
public enum BunShimResolver {
    public static let shimSchemaVersion: Int = 2

    public struct ShimPackageArtifacts: Sendable {
        public let typesEntry: String
        public let exports: [String: [String: String]]
        public let declarationFiles: [String: String]

        public init(
            typesEntry: String,
            exports: [String: [String: String]],
            declarationFiles: [String: String]
        ) {
            self.typesEntry = typesEntry
            self.exports = exports
            self.declarationFiles = declarationFiles
        }
    }

    public static let rewriteTable: [String: BunShimRewrite] = [
        "esbuild": BunShimRewrite(
            originalPackage: "esbuild",
            replacementPackage: "esbuild-wasm",
            reason: "Native Go esbuild binary is unsupported on iPadOS; routed to esbuild-wasm via WASIHost.",
            usesWASIHost: true
        ),
        "@rollup/rollup-darwin-arm64": BunShimRewrite(
            originalPackage: "@rollup/rollup-darwin-arm64",
            replacementPackage: "@rollup/wasm-node",
            reason: "Platform-specific Rollup native binary replaced with portable @rollup/wasm-node.",
            usesWASIHost: true
        ),
        "@rollup/rollup-linux-x64-gnu": BunShimRewrite(
            originalPackage: "@rollup/rollup-linux-x64-gnu",
            replacementPackage: "@rollup/wasm-node",
            reason: "Platform-specific Rollup native binary replaced with portable @rollup/wasm-node.",
            usesWASIHost: true
        ),
        "@rollup/rollup-arm64-gnu": BunShimRewrite(
            originalPackage: "@rollup/rollup-arm64-gnu",
            replacementPackage: "@rollup/wasm-node",
            reason: "Platform-specific Rollup native binary replaced with portable @rollup/wasm-node.",
            usesWASIHost: true
        ),
        "@swc/core": BunShimRewrite(
            originalPackage: "@swc/core",
            replacementPackage: "@swc/wasm",
            reason: "Native SWC N-API binary replaced with @swc/wasm executed via WASIHost.",
            usesWASIHost: true
        ),
        "lightningcss": BunShimRewrite(
            originalPackage: "lightningcss",
            replacementPackage: "lightningcss-wasm",
            reason: "Native Lightning CSS binary replaced with lightningcss-wasm.",
            usesWASIHost: true
        ),
        "@biomejs/biome": BunShimRewrite(
            originalPackage: "@biomejs/biome",
            replacementPackage: "@biomejs/wasm-nodejs",
            reason: "Native Biome CLI binary replaced with @biomejs/wasm-nodejs.",
            usesWASIHost: true
        ),
        "better-sqlite3": BunShimRewrite(
            originalPackage: "better-sqlite3",
            replacementPackage: "bun:sqlite",
            reason: "Native N-API SQLite addon replaced with built-in Apple SQLite3-backed bun:sqlite.",
            usesWASIHost: false
        ),
        "sqlite3": BunShimRewrite(
            originalPackage: "sqlite3",
            replacementPackage: "bun:sqlite",
            reason: "Native N-API sqlite3 addon replaced with built-in Apple SQLite3-backed bun:sqlite.",
            usesWASIHost: false
        ),
        "pg": BunShimRewrite(
            originalPackage: "pg",
            replacementPackage: "@electric-sql/pglite",
            reason: "PostgreSQL WASM shim note: routed pg driver to in-process @electric-sql/pglite WASM runtime.",
            usesWASIHost: true
        ),
        "@electric-sql/pglite": BunShimRewrite(
            originalPackage: "@electric-sql/pglite",
            replacementPackage: "@electric-sql/pglite",
            reason: "PostgreSQL WASM shim note: executed via WebKit WASIHost WebAssembly engine.",
            usesWASIHost: true
        ),
    ]

    private static let blockedExtensions: [String] = [".node", ".dylib", ".so", ".dll"]
    private static let approvedSystemPrefixes: [String] = [
        "/System/Library/Frameworks/",
        "/System/Library/PrivateFrameworks/",
    ]

    /// Rewrites supported native packages to WASM/built-in shims and flags blocked native addons.
    public static func resolveDependencies(_ dependencies: [String: String]) -> BunShimResolutionResult {
        var resolved: [String: String] = [:]
        var rewrites: [BunShimRewrite] = []
        var blocked: [String] = []
        var warnings: [String] = []

        for pkg in dependencies.keys.sorted() {
            let version = dependencies[pkg] ?? "*"

            if let rewrite = rewriteTable[pkg] {
                rewrites.append(rewrite)
                let target = rewrite.replacementPackage
                if target == "bun:sqlite" {
                    resolved[target] = "builtin"
                } else if pkg == target {
                    resolved[target] = version
                } else if resolved[target] == nil {
                    resolved[target] = (pkg == "pg") ? "*" : version
                }
                warnings.append("\(rewrite.originalPackage) -> \(rewrite.replacementPackage): \(rewrite.reason)")
                continue
            }

            if isBlockedNativeAddon(filename: pkg) || isBlockedNativeAddon(filename: version) {
                blocked.append(pkg)
                warnings.append(nativeAddonErrorMessage(for: pkg))
                continue
            }

            resolved[pkg] = version
        }

        return BunShimResolutionResult(
            resolvedPackages: resolved,
            rewrites: rewrites,
            blockedNativePackages: blocked,
            warnings: warnings
        )
    }

    /// Returns `true` when `filename` refers to a dynamically loaded binary addon outside approved system paths.
    public static func isBlockedNativeAddon(filename: String) -> Bool {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if approvedSystemPrefixes.contains(where: { trimmed.hasPrefix($0) }) {
            return false
        }

        let lower = trimmed.lowercased()
        if blockedExtensions.contains(where: { lower.hasSuffix($0) }) {
            return true
        }
        // Also catch versioned shared libraries such as `libfoo.so.1` or `libfoo.so.1.2`
        // while allowing JS/TS files or packages like `foo.so.js`.
        if lower.range(of: #"\.so(\.[0-9]+)+$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    /// Produces an actionable App Store Review Guideline 2.5.2 error message for blocked native addons.
    public static func nativeAddonErrorMessage(for filename: String) -> String {
        """
        Blocked native binary addon '\(filename)': iPadOS and App Store Review Guideline 2.5.2 prohibit loading \
        executable native code (.node/.dylib/.so/.dll) at runtime. Replace with a pure-JS/WASM/WASI package \
        (executed in WASIHost) or use built-in 'bun:sqlite'.
        """
    }

    /// Returns `true` when an optional/platform package targets a host OS, CPU, or libc incompatible with `vibearbor-ios` (iOS arm64).
    public static func isPlatformOptionalNativePackage(
        _ name: String,
        os: [String]? = nil,
        cpu: [String]? = nil,
        libc: [String]? = nil
    ) -> Bool {
        let lowerName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // Never filter out explicit WASM builds.
        if !isExplicitWasmPackage(lowerName) {
            if lowerName == "fsevents" {
                return true
            }
            if lowerName.hasPrefix("@tailwindcss/oxide-")
                || lowerName.hasPrefix("@rolldown/binding-")
                || lowerName.hasPrefix("@esbuild/")
                || lowerName.hasPrefix("lightningcss-")
                || lowerName.hasPrefix("@rollup/rollup-")
                || lowerName.hasPrefix("@remotion/compositor-")
                || lowerName.hasPrefix("@swc/core-")
                || lowerName.hasPrefix("@biomejs/cli-")
                || lowerName.hasPrefix("@parcel/watcher-")
                || lowerName.hasPrefix("@img/sharp-")
                || lowerName.hasPrefix("@img/sharp-libvips-")
                || lowerName.hasPrefix("@typescript/typescript-")
                || lowerName.hasPrefix("@typescript/native-preview-")
            {
                return true
            }
            if lowerName.hasPrefix("esbuild-") && containsPlatformToken(lowerName) {
                return true
            }
        }

        if let os, !os.isEmpty {
            if isConstraintIncompatible(os, target: "ios") {
                return true
            }
        }
        if let cpu, !cpu.isEmpty {
            if isConstraintIncompatible(cpu, target: "arm64") {
                return true
            }
        }
        if let libc, !libc.isEmpty {
            // iPadOS does not use glibc or musl native addons.
            let positives = libc.filter { !$0.hasPrefix("!") }
            if !positives.isEmpty {
                return true
            }
        }

        return false
    }

    /// Classifies packages that are shimmed at build time or skipped cleanly on iPadOS instead of downloading desktop native binaries.
    /// Returns `(skipped: false, reason)` when handled by a VibeArbor shim/oxc compiler, or `(skipped: true, reason)` when omitted.
    public static func isBuildTimeShimmedOrSkippedPackage(_ name: String) -> (skipped: Bool, reason: String)? {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "esbuild":
            return (
                skipped: false,
                reason: rewriteTable["esbuild"]?.reason
                    ?? "Native esbuild is shimmed to VibeArbor oxc / esbuild-wasm."
            )
        case "rolldown":
            return (
                skipped: false,
                reason: "Native rolldown bundler is shimmed to VibeArbor's built-in oxc module compiler and prebundler."
            )
        case "rollup":
            return (
                skipped: false,
                reason: "Rollup native bindings are shimmed to VibeArbor oxc / @rollup/wasm-node."
            )
        case "lightningcss":
            return (
                skipped: false,
                reason: rewriteTable["lightningcss"]?.reason
                    ?? "Native lightningcss is shimmed to VibeArbor CSS / lightningcss-wasm."
            )
        case "@swc/core":
            return (
                skipped: false,
                reason: rewriteTable["@swc/core"]?.reason
                    ?? "Native @swc/core is shimmed to @swc/wasm via WASIHost."
            )
        case "@biomejs/biome":
            return (
                skipped: false,
                reason: rewriteTable["@biomejs/biome"]?.reason
                    ?? "Native @biomejs/biome is shimmed to @biomejs/wasm-nodejs."
            )
        case "@tailwindcss/oxide":
            return (
                skipped: true,
                reason: "Native @tailwindcss/oxide scanner is skipped on iPadOS; VibeArbor uses its built-in Rust oxc Tailwind candidate scanner and pure-JS Tailwind v4 compiler."
            )
        case "fsevents":
            return (
                skipped: true,
                reason: "macOS fsevents native file watcher is skipped on iPadOS; VibeArbor uses its built-in APFS watcher."
            )
        case "@playwright/test", "playwright", "puppeteer", "chromium":
            return (
                skipped: true,
                reason: "Headless desktop browser binary '\(name)' is skipped on iPadOS (App Store Guideline 2.5.2); use VibeArbor's embedded WKWebView BrowserPane."
            )
        case "sharp", "ffmpeg-static":
            return (
                skipped: true,
                reason: "Native desktop binary package '\(name)' is skipped on iPadOS (App Store Guideline 2.5.2)."
            )
        default:
            if lower.hasPrefix("@remotion/compositor-") {
                return (
                    skipped: true,
                    reason: "Remotion native compositor binary '\(name)' is skipped on iPadOS (App Store Guideline 2.5.2)."
                )
            }
            return nil
        }
    }

    // MARK: - TypeScript Shim Declarations & Self-Healing

    public static func shimTypeArtifacts(for packageName: String) -> ShimPackageArtifacts? {
        switch packageName {
        case "rolldown":
            return rolldownShimArtifacts
        case "rollup":
            return rollupShimArtifacts
        case "esbuild":
            return esbuildShimArtifacts
        case "lightningcss":
            return lightningcssShimArtifacts
        default:
            return nil
        }
    }

    /// Writes `package.json`, `index.js`, and optional `.d.ts` declaration files for a VibeArbor shim package.
    public static func writeShimPackageFiles(
        installName: String,
        version: String,
        shimTarget: String?,
        destURL: URL
    ) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: destURL.path) {
            try fm.createDirectory(at: destURL, withIntermediateDirectories: true)
        }

        let artifacts = shimTypeArtifacts(for: installName)
        var manifest: [String: Any] = [
            "name": installName,
            "version": version,
            "main": "index.js",
            "vibearborShim": true,
            "vibearborShimSchemaVersion": shimSchemaVersion,
            "shimTarget": shimTarget ?? "",
        ]
        if let artifacts {
            manifest["types"] = artifacts.typesEntry
            manifest["exports"] = artifacts.exports
        }
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: destURL.appendingPathComponent("package.json"), options: .atomic)

        let indexContent: String
        if shimTarget == "bun:sqlite" {
            indexContent = "module.exports = require('bun:sqlite');\n"
        } else {
            let escapedName = installName.replacingOccurrences(of: "'", with: "\\'")
            indexContent = "module.exports = { __vibearborShim: true, packageName: '\(escapedName)' };\n"
        }
        try indexContent.write(to: destURL.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)

        if let artifacts {
            for (relPath, contents) in artifacts.declarationFiles {
                let fileURL = destURL.appendingPathComponent(relPath)
                let parent = fileURL.deletingLastPathComponent()
                if !fm.fileExists(atPath: parent.path) {
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                }
                try contents.write(to: fileURL, atomically: true, encoding: .utf8)
            }
        }
    }

    /// Walks upward from `cwd` within `sandbox.resolvedRoot` and upgrades legacy `"vibearborShim": true`
    /// bundler stubs in-place so existing `node_modules` gain `.d.ts` declarations without reinstalling.
    public static func upgradeInstalledShimDeclarations(from cwd: String, sandbox: SandboxPolicy) {
        guard case let .success(safeStart) = sandbox.resolvePath(cwd, relativeTo: cwd) else {
            return
        }
        let fm = FileManager.default
        let targetPackages = ["rolldown", "rollup", "esbuild", "lightningcss"]
        var current = safeStart

        while true {
            for pkgName in targetPackages {
                let rel = "node_modules/\(pkgName)"
                let candidate = (current as NSString).appendingPathComponent(rel)
                guard case let .success(resolvedDir) = sandbox.resolvePath(candidate, relativeTo: current) else {
                    continue
                }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: resolvedDir, isDirectory: &isDir), isDir.boolValue else {
                    continue
                }
                let pkgJSONCandidate = (resolvedDir as NSString).appendingPathComponent("package.json")
                guard case let .success(pkgJSONPath) = sandbox.resolvePath(pkgJSONCandidate, relativeTo: resolvedDir),
                      let rawData = try? Data(contentsOf: URL(fileURLWithPath: pkgJSONPath)),
                      let dict = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any],
                      (dict["vibearborShim"] as? Bool) == true
                else {
                    continue
                }
                let existingSchema = dict["vibearborShimSchemaVersion"] as? Int ?? 0
                let dtsPath = (resolvedDir as NSString).appendingPathComponent("index.d.ts")
                if existingSchema < shimSchemaVersion || !fm.fileExists(atPath: dtsPath) {
                    let version = (dict["version"] as? String) ?? "0.0.0-shim"
                    let shimTarget = (dict["shimTarget"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    try? writeShimPackageFiles(
                        installName: pkgName,
                        version: version,
                        shimTarget: shimTarget,
                        destURL: URL(fileURLWithPath: resolvedDir, isDirectory: true)
                    )
                }
            }

            if current == sandbox.resolvedRoot || current == "/" {
                break
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty {
                break
            }
            if parent != sandbox.resolvedRoot && !parent.hasPrefix(sandbox.resolvedRoot + "/") {
                break
            }
            current = parent
        }
    }

    private static let rolldownShimArtifacts = ShimPackageArtifacts(
        typesEntry: "./index.d.ts",
        exports: [
            ".": ["types": "./index.d.ts", "default": "./index.js"],
            "./parseAst": ["types": "./parseAst.d.ts", "default": "./index.js"],
            "./plugins": ["types": "./plugins.d.ts", "default": "./index.js"],
            "./utils": ["types": "./utils.d.ts", "default": "./index.js"],
            "./experimental": ["types": "./experimental.d.ts", "default": "./index.js"],
            "./filter": ["types": "./filter.d.ts", "default": "./index.js"],
            "./*": ["types": "./index.d.ts", "default": "./index.js"],
        ],
        declarationFiles: [
            "index.d.ts": #"""
            export type MaybePromise<T> = T | Promise<T>;
            export type NullValue<T = void> = T | null | undefined | void;

            export type ObjectHook<T, O = Record<string, unknown>> =
              | T
              | ({ handler: T; order?: "pre" | "post" | null } & O);

            export type StringFilter = string | RegExp | Array<string | RegExp>;
            export interface HookFilter {
              id?: StringFilter | { include?: StringFilter; exclude?: StringFilter };
              code?: StringFilter | { include?: StringFilter; exclude?: StringFilter };
              moduleType?: ModuleTypeFilter;
            }

            export type ModuleFormat = "es" | "cjs" | "iife" | "umd" | "amd" | "system" | "module" | "commonjs";
            export type ModuleType = "js" | "jsx" | "ts" | "tsx" | "json" | "text" | "base64" | "dataurl" | "binary" | "empty" | (string & {});
            export type ModuleTypeFilter = ModuleType[] | { include?: ModuleType[]; exclude?: ModuleType[] };
            export type ImportKind =
              | "import-statement"
              | "require-call"
              | "dynamic-import"
              | "require-resolve"
              | "import-rule"
              | "url-token"
              | "new-url"
              | "hot-accept"
              | (string & {});

            export interface CustomPluginOptions {
              [plugin: string]: any;
            }

            export interface ExistingRawSourceMap {
              file?: string | null;
              mappings: string;
              names: string[];
              sources: (string | null)[];
              sourcesContent?: (string | null)[];
              sourceRoot?: string;
              version: number;
              x_google_ignoreList?: number[];
            }

            export interface SourceMap {
              file: string;
              mappings: string;
              names: string[];
              sources: string[];
              sourcesContent: (string | null)[];
              version: number;
              toString(): string;
              toUrl(): string;
            }

            export type SourceMapInput = ExistingRawSourceMap | string | { mappings: "" } | null | undefined;

            export interface SourceDescription {
              code: string;
              map?: SourceMapInput;
              ast?: any;
              moduleSideEffects?: boolean | "no-treeshake" | null;
              meta?: CustomPluginOptions | null;
              moduleType?: ModuleType;
            }

            export interface PartialResolvedId {
              id: string;
              external?: boolean | "absolute" | "relative";
              meta?: CustomPluginOptions;
              moduleSideEffects?: boolean | "no-treeshake" | null;
              resolvedBy?: string;
              packageJsonPath?: string;
            }

            export interface ResolvedId {
              id: string;
              external: boolean | "absolute";
              meta: CustomPluginOptions;
              moduleSideEffects: boolean | "no-treeshake";
              resolvedBy: string;
            }

            export interface ModuleInfo {
              id: string;
              code: string | null;
              ast: any;
              isEntry: boolean;
              isExternal: boolean;
              importers: string[];
              dynamicImporters: string[];
              importedIds: string[];
              dynamicallyImportedIds: string[];
              exports: string[];
              meta: CustomPluginOptions;
              moduleSideEffects: boolean | "no-treeshake";
              [key: string]: any;
            }

            export interface OutputChunk {
              type: "chunk";
              fileName: string;
              name: string;
              code: string;
              map: SourceMap | null;
              facadeModuleId: string | null;
              isEntry: boolean;
              isDynamicEntry: boolean;
              imports: string[];
              dynamicImports: string[];
              exports: string[];
              modules: Record<string, any>;
              moduleIds: string[];
              [key: string]: any;
            }

            export interface OutputAsset {
              type: "asset";
              fileName: string;
              name?: string;
              names: string[];
              originalFileName?: string | null;
              originalFileNames: string[];
              source: string | Uint8Array;
              [key: string]: any;
            }

            export interface OutputBundle {
              [fileName: string]: OutputAsset | OutputChunk;
            }

            export interface PluginContextMeta {
              rollupVersion?: string;
              rolldownVersion?: string;
              watchMode?: boolean;
              [key: string]: any;
            }

            export interface MinimalPluginContext {
              meta: PluginContextMeta;
              debug: (...args: any[]) => void;
              info: (...args: any[]) => void;
              warn: (...args: any[]) => void;
              error: (err: any) => never;
              [key: string]: any;
            }

            export interface PluginContext extends MinimalPluginContext {
              addWatchFile: (id: string) => void;
              emitFile: (emittedFile: any) => string;
              getFileName: (assetReferenceId: string) => string;
              getModuleIds: () => IterableIterator<string>;
              getModuleInfo: (id: string) => ModuleInfo | null;
              getWatchFiles: () => string[];
              load: (options: any) => Promise<ModuleInfo>;
              parse: (input: string, options?: any) => any;
              resolve: (source: string, importer?: string, options?: any) => Promise<ResolvedId | null>;
              setAssetSource: (assetReferenceId: string, source: string | Uint8Array) => void;
              [key: string]: any;
            }

            export interface TransformPluginContext extends PluginContext {
              getCombinedSourcemap: () => SourceMap;
            }

            export interface ResolveIdExtraOptions {
              custom?: CustomPluginOptions;
              isEntry: boolean;
              kind?: ImportKind;
              attributes?: Record<string, string>;
              importerAttributes?: Record<string, string>;
              [key: string]: any;
            }

            export type ResolveIdResult = string | null | undefined | false | PartialResolvedId;

            export interface LoadExtraOptions {
              [key: string]: any;
            }

            export type LoadResult = NullValue | string | SourceDescription;

            export interface RollupLog {
              message: string;
              code?: string;
              id?: string;
              plugin?: string;
              hook?: string;
              loc?: { file?: string; line: number; column: number };
              frame?: string;
              [key: string]: any;
            }

            export interface RollupError extends RollupLog {
              stack?: string;
              cause?: unknown;
              watchFiles?: string[];
            }

            export interface FunctionPluginHooks {
              options: ObjectHook<any>;
              buildStart: ObjectHook<any>;
              resolveId: ObjectHook<any>;
              load: ObjectHook<any>;
              transform: ObjectHook<any>;
              moduleParsed: ObjectHook<any>;
              resolveDynamicImport: ObjectHook<any>;
              buildEnd: ObjectHook<any>;
              onLog: ObjectHook<any>;
              outputOptions: ObjectHook<any>;
              renderStart: ObjectHook<any>;
              renderChunk: ObjectHook<any>;
              augmentChunkHash: ObjectHook<any>;
              generateBundle: ObjectHook<any>;
              writeBundle: ObjectHook<any>;
              closeBundle: ObjectHook<any>;
              watchChange: ObjectHook<any>;
              closeWatcher: ObjectHook<any>;
              banner: ObjectHook<any>;
              footer: ObjectHook<any>;
              intro: ObjectHook<any>;
              outro: ObjectHook<any>;
              renderDynamicImport: ObjectHook<any>;
              resolveFileUrl: ObjectHook<any>;
              resolveImportMeta: ObjectHook<any>;
            }

            export interface Plugin<A = any> extends Partial<FunctionPluginHooks> {
              name: string;
              version?: string;
              api?: A;
            }

            export type RolldownPlugin<A = any> = Plugin<A>;
            export type RolldownPluginOption<A = any> =
              | MaybePromise<Plugin<A> | null | undefined | false | RolldownPluginOption<A>[]>;

            export type InputOption = string | string[] | Record<string, string>;

            export interface WatcherOptions {
              buildDelay?: number;
              clearScreen?: boolean;
              exclude?: StringFilter;
              include?: StringFilter;
              skipWrite?: boolean;
              [key: string]: any;
            }

            export interface InputOptions {
              input?: InputOption;
              external?: any;
              plugins?: RolldownPluginOption;
              watch?: WatcherOptions | false;
              [key: string]: any;
            }

            export interface OutputOptions {
              dir?: string;
              file?: string;
              format?: ModuleFormat;
              sourcemap?: boolean | "inline" | "hidden";
              [key: string]: any;
            }

            export interface RolldownOptions extends InputOptions {
              output?: OutputOptions | OutputOptions[];
            }

            export interface RolldownOutput {
              output: [OutputChunk, ...(OutputChunk | OutputAsset)[]];
            }

            export interface RolldownBuild {
              generate: (output?: OutputOptions) => Promise<RolldownOutput>;
              write: (output?: OutputOptions) => Promise<RolldownOutput>;
              close: () => Promise<void>;
              [key: string]: any;
            }

            export type RolldownWatcherEvent =
              | { code: "START" }
              | { code: "BUNDLE_START"; input?: InputOption; output: readonly string[] }
              | { code: "BUNDLE_END"; duration: number; input?: InputOption; output: readonly string[]; result: RolldownBuild }
              | { code: "END" }
              | { code: "ERROR"; error: RollupError; result?: RolldownBuild };

            export interface RolldownWatcher {
              on: (event: string, listener: (...args: any[]) => any) => this;
              close: () => Promise<void>;
              [key: string]: any;
            }

            export class RolldownMagicString {
              constructor(str: string, options?: any);
              toString(): string;
              [key: string]: any;
            }

            export declare const VERSION: string;
            export declare function rolldown(input: InputOptions): Promise<RolldownBuild>;
            export declare function build(options: RolldownOptions | RolldownOptions[]): Promise<RolldownOutput | RolldownOutput[]>;
            export declare function watch(input: RolldownOptions | RolldownOptions[]): RolldownWatcher;
            """#,
            "parseAst.d.ts": #"""
            export declare function parseAst(input: string, options?: any): any;
            export declare function parseAstAsync(input: string, options?: any): Promise<any>;
            """#,
            "plugins.d.ts": #"""
            export declare function esmExternalRequirePlugin(options?: any): any;
            """#,
            "utils.d.ts": #"""
            export namespace ESTree {
              export interface Node {
                type: string;
                start?: number;
                end?: number;
                [key: string]: any;
              }
              export interface Program extends Node {
                type: "Program";
                body: any[];
              }
            }
            export interface MinifyOptions { [key: string]: any; }
            export interface MinifyResult { code: string; map?: any; errors?: any[]; }
            export interface ParserOptions { [key: string]: any; }
            export interface ParseResult { program: ESTree.Program; module: any; comments: any[]; errors: any[]; }
            export interface TransformOptions { [key: string]: any; }
            export interface TransformResult { code: string; map?: any; errors?: any[]; helpersUsed?: Record<string, string>; }
            export interface VisitorObject { [key: string]: any; }
            export declare class Visitor { constructor(object?: VisitorObject); visit(node: any): void; }
            export declare function minify(filename: string, sourceText: string, options?: MinifyOptions): Promise<MinifyResult>;
            export declare function minifySync(filename: string, sourceText: string, options?: MinifyOptions): MinifyResult;
            export declare function parse(filename: string, sourceText: string, options?: ParserOptions): Promise<ParseResult>;
            export declare function parseSync(filename: string, sourceText: string, options?: ParserOptions): ParseResult;
            """#,
            "experimental.d.ts": #"""
            export interface DevWatchOptions {
              [key: string]: any;
            }
            """#,
            "filter.d.ts": #"""
            export declare function withFilter<T>(plugin: T, filter?: any): T;
            """#,
        ]
    )

    private static let rollupShimArtifacts = ShimPackageArtifacts(
        typesEntry: "./index.d.ts",
        exports: [
            ".": ["types": "./index.d.ts", "default": "./index.js"],
            "./parseAst": ["types": "./parseAst.d.ts", "default": "./index.js"],
            "./*": ["types": "./index.d.ts", "default": "./index.js"],
        ],
        declarationFiles: [
            "index.d.ts": #"""
            export type ObjectHook<T, O = Record<string, unknown>> =
              | T
              | ({ handler: T; order?: "pre" | "post" | null } & O);

            export type ModuleFormat = "es" | "cjs" | "iife" | "umd" | "amd" | "system" | "module" | "commonjs";

            export interface CustomPluginOptions { [plugin: string]: any; }
            export interface ExistingRawSourceMap {
              file?: string | null;
              mappings: string;
              names: string[];
              sources: (string | null)[];
              sourcesContent?: (string | null)[];
              version: number;
            }
            export interface SourceMap {
              file: string;
              mappings: string;
              names: string[];
              sources: string[];
              sourcesContent: (string | null)[];
              version: number;
              toString(): string;
              toUrl(): string;
            }
            export type SourceMapInput = ExistingRawSourceMap | string | { mappings: "" } | null | undefined;
            export interface SourceDescription {
              code: string;
              map?: SourceMapInput;
              ast?: any;
              moduleSideEffects?: boolean | "no-treeshake" | null;
              meta?: CustomPluginOptions | null;
            }
            export interface PartialResolvedId {
              id: string;
              external?: boolean | "absolute" | "relative";
              meta?: CustomPluginOptions;
              moduleSideEffects?: boolean | "no-treeshake" | null;
              resolvedBy?: string;
            }
            export interface ResolvedId {
              id: string;
              external: boolean | "absolute";
              meta: CustomPluginOptions;
              moduleSideEffects: boolean | "no-treeshake";
              resolvedBy: string;
            }
            export type ResolveIdResult = string | null | undefined | false | PartialResolvedId;
            export type LoadResult = string | null | undefined | void | SourceDescription;

            export interface ModuleInfo {
              id: string;
              code: string | null;
              ast: any;
              isEntry: boolean;
              isExternal: boolean;
              importers: string[];
              dynamicImporters: string[];
              importedIds: string[];
              dynamicallyImportedIds: string[];
              meta: CustomPluginOptions;
              [key: string]: any;
            }

            export interface OutputChunk {
              type: "chunk";
              fileName: string;
              name: string;
              code: string;
              map: SourceMap | null;
              isEntry: boolean;
              isDynamicEntry: boolean;
              imports: string[];
              dynamicImports: string[];
              exports: string[];
              modules: Record<string, any>;
              [key: string]: any;
            }
            export interface OutputAsset {
              type: "asset";
              fileName: string;
              name?: string;
              names: string[];
              source: string | Uint8Array;
              [key: string]: any;
            }
            export interface OutputBundle { [fileName: string]: OutputAsset | OutputChunk; }

            export interface PluginContextMeta {
              rollupVersion: string;
              watchMode: boolean;
              [key: string]: any;
            }
            export interface MinimalPluginContext {
              meta: PluginContextMeta;
              debug: (...args: any[]) => void;
              info: (...args: any[]) => void;
              warn: (...args: any[]) => void;
              error: (err: any) => never;
              [key: string]: any;
            }
            export interface PluginContext extends MinimalPluginContext {
              addWatchFile: (id: string) => void;
              emitFile: (emittedFile: any) => string;
              getFileName: (assetReferenceId: string) => string;
              getModuleIds: () => IterableIterator<string>;
              getModuleInfo: (id: string) => ModuleInfo | null;
              getWatchFiles: () => string[];
              load: (options: any) => Promise<ModuleInfo>;
              parse: (input: string, options?: any) => any;
              resolve: (source: string, importer?: string, options?: any) => Promise<ResolvedId | null>;
              setAssetSource: (assetReferenceId: string, source: string | Uint8Array) => void;
              [key: string]: any;
            }
            export interface TransformPluginContext extends PluginContext {
              getCombinedSourcemap: () => SourceMap;
            }

            export interface RollupLog {
              message: string;
              code?: string;
              id?: string;
              plugin?: string;
              loc?: { file?: string; line: number; column: number };
              [key: string]: any;
            }
            export interface RollupError extends RollupLog {
              stack?: string;
              cause?: unknown;
            }

            export interface FunctionPluginHooks {
              options: ObjectHook<any>;
              buildStart: ObjectHook<any>;
              resolveId: ObjectHook<any>;
              load: ObjectHook<any>;
              transform: ObjectHook<any>;
              moduleParsed: ObjectHook<any>;
              resolveDynamicImport: ObjectHook<any>;
              buildEnd: ObjectHook<any>;
              onLog: ObjectHook<any>;
              outputOptions: ObjectHook<any>;
              renderStart: ObjectHook<any>;
              renderChunk: ObjectHook<any>;
              augmentChunkHash: ObjectHook<any>;
              generateBundle: ObjectHook<any>;
              writeBundle: ObjectHook<any>;
              closeBundle: ObjectHook<any>;
              watchChange: ObjectHook<any>;
              closeWatcher: ObjectHook<any>;
              banner: ObjectHook<any>;
              footer: ObjectHook<any>;
              intro: ObjectHook<any>;
              outro: ObjectHook<any>;
              renderDynamicImport: ObjectHook<any>;
              resolveFileUrl: ObjectHook<any>;
              resolveImportMeta: ObjectHook<any>;
            }
            export type PluginHooks = FunctionPluginHooks;

            export interface Plugin<A = any> extends Partial<FunctionPluginHooks> {
              name: string;
              version?: string;
              api?: A;
            }

            export type InputOption = string | string[] | Record<string, string>;
            export interface WatcherOptions { [key: string]: any; }
            export interface InputOptions {
              input?: InputOption;
              external?: any;
              plugins?: any;
              watch?: WatcherOptions | false;
              [key: string]: any;
            }
            export interface OutputOptions {
              dir?: string;
              file?: string;
              format?: ModuleFormat;
              sourcemap?: boolean | "inline" | "hidden";
              [key: string]: any;
            }
            export interface RollupOptions extends InputOptions {
              output?: OutputOptions | OutputOptions[];
            }
            export interface RollupOutput {
              output: [OutputChunk, ...(OutputChunk | OutputAsset)[]];
            }
            export interface RollupBuild {
              generate: (output?: OutputOptions) => Promise<RollupOutput>;
              write: (output?: OutputOptions) => Promise<RollupOutput>;
              close: () => Promise<void>;
              [key: string]: any;
            }
            export type RollupWatcherEvent =
              | { code: "START" }
              | { code: "BUNDLE_START"; input?: InputOption; output: readonly string[] }
              | { code: "BUNDLE_END"; duration: number; input?: InputOption; output: readonly string[]; result: RollupBuild }
              | { code: "END" }
              | { code: "ERROR"; error: RollupError; result?: RollupBuild };
            export interface RollupWatcher {
              on: (event: string, listener: (...args: any[]) => any) => this;
              close: () => Promise<void>;
              [key: string]: any;
            }

            export declare const VERSION: string;
            export declare function rollup(input: InputOptions): Promise<RollupBuild>;
            export declare function watch(config: RollupOptions | RollupOptions[]): RollupWatcher;
            """#,
            "parseAst.d.ts": #"""
            export declare function parseAst(input: string, options?: any): any;
            export declare function parseAstAsync(input: string, options?: any): Promise<any>;
            """#,
        ]
    )

    private static let esbuildShimArtifacts = ShimPackageArtifacts(
        typesEntry: "./index.d.ts",
        exports: [
            ".": ["types": "./index.d.ts", "default": "./index.js"],
            "./*": ["types": "./index.d.ts", "default": "./index.js"],
        ],
        declarationFiles: [
            "index.d.ts": #"""
            export type Loader = "base64" | "binary" | "copy" | "css" | "dataurl" | "default" | "empty" | "file" | "js" | "json" | "jsx" | "local-css" | "text" | "ts" | "tsx" | (string & {});
            export type Format = "iife" | "cjs" | "esm";
            export type Platform = "browser" | "node" | "neutral";
            export type Charset = "ascii" | "utf8";
            export type Drop = "console" | "debugger";

            export interface Location {
              file: string;
              namespace: string;
              line: number;
              column: number;
              length: number;
              lineText: string;
              suggestion: string;
            }
            export interface Message {
              id: string;
              pluginName: string;
              text: string;
              location: Location | null;
              notes: any[];
              detail: any;
            }
            export interface OutputFile {
              path: string;
              contents: Uint8Array;
              hash: string;
              text: string;
            }
            export interface Metafile {
              inputs: Record<string, any>;
              outputs: Record<string, any>;
            }
            export interface Plugin {
              name: string;
              setup: (build: any) => void | Promise<void>;
            }
            export interface CommonOptions {
              sourcemap?: boolean | "linked" | "inline" | "external" | "both";
              legalComments?: "none" | "inline" | "eof" | "linked" | "external";
              sourceRoot?: string;
              sourcesContent?: boolean;
              format?: Format;
              globalName?: string;
              target?: string | string[];
              supported?: Record<string, boolean>;
              platform?: Platform;
              mangleProps?: RegExp;
              reserveProps?: RegExp;
              mangleQuoted?: boolean;
              mangleCache?: Record<string, string | false>;
              drop?: Drop[];
              dropLabels?: string[];
              minify?: boolean;
              minifyWhitespace?: boolean;
              minifyIdentifiers?: boolean;
              minifySyntax?: boolean;
              charset?: Charset;
              treeShaking?: boolean;
              ignoreAnnotations?: boolean;
              jsx?: "transform" | "preserve" | "automatic";
              jsxFactory?: string;
              jsxFragment?: string;
              jsxImportSource?: string;
              jsxDev?: boolean;
              jsxSideEffects?: boolean;
              define?: Record<string, string>;
              pure?: string[];
              keepNames?: boolean;
              color?: boolean;
              logLevel?: "verbose" | "debug" | "info" | "warning" | "error" | "silent";
              logLimit?: number;
              logOverride?: Record<string, string>;
              tsconfigRaw?: string | Record<string, any>;
              [key: string]: any;
            }
            export interface TransformOptions extends CommonOptions {
              loader?: Loader;
              banner?: string;
              footer?: string;
              sourcefile?: string;
            }
            export interface TransformResult<T extends TransformOptions = TransformOptions> {
              code: string;
              map: string;
              warnings: Message[];
              mangleCache?: Record<string, string>;
              legalComments?: string;
              [key: string]: any;
            }
            export interface BuildOptions extends CommonOptions {
              entryPoints?: any;
              bundle?: boolean;
              splitting?: boolean;
              preserveSymlinks?: boolean;
              outfile?: string;
              outdir?: string;
              outbase?: string;
              outExtension?: Record<string, string>;
              external?: string[];
              packages?: "bundle" | "external";
              alias?: Record<string, string>;
              loader?: Record<string, Loader>;
              resolveExtensions?: string[];
              mainFields?: string[];
              conditions?: string[];
              write?: boolean;
              metafile?: boolean;
              plugins?: Plugin[];
              banner?: Record<string, string>;
              footer?: Record<string, string>;
              tsconfig?: string;
              [key: string]: any;
            }
            export interface BuildResult<T extends BuildOptions = BuildOptions> {
              errors: Message[];
              warnings: Message[];
              outputFiles?: OutputFile[];
              metafile?: Metafile;
              mangleCache?: Record<string, string>;
              [key: string]: any;
            }

            export declare const version: string;
            export declare function transform<T extends TransformOptions>(input: string | Uint8Array, options?: T): Promise<TransformResult<T>>;
            export declare function transformSync<T extends TransformOptions>(input: string | Uint8Array, options?: T): TransformResult<T>;
            export declare function build<T extends BuildOptions>(options: T): Promise<BuildResult<T>>;
            export declare function buildSync<T extends BuildOptions>(options: T): BuildResult<T>;
            """#,
        ]
    )

    private static let lightningcssShimArtifacts = ShimPackageArtifacts(
        typesEntry: "./index.d.ts",
        exports: [
            ".": ["types": "./index.d.ts", "default": "./index.js"],
            "./*": ["types": "./index.d.ts", "default": "./index.js"],
        ],
        declarationFiles: [
            "index.d.ts": #"""
            export type CustomAtRules = Record<string, any>;
            export type Targets = Record<string, number>;
            export interface CSSModulesConfig {
              pattern?: string;
              dashedIdents?: boolean;
              grid?: boolean;
              pure?: boolean;
              animation?: boolean;
              container?: boolean;
              customIdents?: boolean;
              [key: string]: any;
            }
            export type Visitor<C extends CustomAtRules = CustomAtRules> = Record<string, any>;
            export interface BaseOptions<C extends CustomAtRules = CustomAtRules> {
              filename: string;
              minify?: boolean;
              sourceMap?: boolean;
              inputSourceMap?: string;
              projectRoot?: string;
              targets?: Targets;
              drafts?: { customMedia?: boolean; [key: string]: any };
              nonStandard?: { deepSelectorCombinator?: boolean; [key: string]: any };
              include?: number;
              exclude?: number;
              analyzeDependencies?: boolean | { preserveImports?: boolean };
              errorRecovery?: boolean;
              cssModules?: boolean | CSSModulesConfig;
              unusedSymbols?: string[];
              visitor?: Visitor<C>;
              customAtRules?: C;
              [key: string]: any;
            }
            export interface TransformOptions<C extends CustomAtRules = CustomAtRules> extends BaseOptions<C> {
              code: Uint8Array;
            }
            export interface BundleOptions<C extends CustomAtRules = CustomAtRules> extends BaseOptions<C> {
              resolver?: any;
            }
            export interface BundleAsyncOptions<C extends CustomAtRules = CustomAtRules> extends BaseOptions<C> {
              resolver?: any;
            }
            export interface TransformResult {
              code: Uint8Array;
              map?: Uint8Array;
              exports?: Record<string, any>;
              references?: Record<string, any>;
              dependencies?: any[];
              warnings?: any[];
            }

            export declare function transform<C extends CustomAtRules = CustomAtRules>(options: TransformOptions<C>): TransformResult;
            export declare function bundle<C extends CustomAtRules = CustomAtRules>(options: BundleOptions<C>): TransformResult;
            export declare function bundleAsync<C extends CustomAtRules = CustomAtRules>(options: BundleAsyncOptions<C>): Promise<TransformResult>;
            export declare function browserslistToTargets(browserslist: string[]): Targets;

            declare namespace LightningCSS {
              export type {
                CustomAtRules,
                Targets,
                CSSModulesConfig,
                Visitor,
                TransformOptions,
                BundleOptions,
                BundleAsyncOptions,
                TransformResult,
              };
              export { transform, bundle, bundleAsync, browserslistToTargets };
            }
            export default LightningCSS;
            """#,
        ]
    )

    private static func isExplicitWasmPackage(_ lowerName: String) -> Bool {
        lowerName.contains("-wasm") || lowerName.contains("wasm-") || lowerName.hasSuffix("/wasm")
    }

    private static func containsPlatformToken(_ lowerName: String) -> Bool {
        let tokens = [
            "darwin", "linux", "win32", "freebsd", "openbsd", "netbsd", "sunos", "android",
            "arm64", "x64", "ia32", "ppc64", "s390x", "riscv64", "mips",
        ]
        return tokens.contains { lowerName.contains($0) }
    }

    private static func isConstraintIncompatible(_ values: [String], target: String) -> Bool {
        let normalized = values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        if normalized.contains("!\(target)") {
            return true
        }
        let positives = normalized.filter { !$0.hasPrefix("!") && !$0.isEmpty }
        if !positives.isEmpty && !positives.contains(target) {
            return true
        }
        return false
    }
}
