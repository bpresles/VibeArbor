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
        // Also catch versioned shared libraries such as `libfoo.so.1`
        if lower.contains(".so.") {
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
}
