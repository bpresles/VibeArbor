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
