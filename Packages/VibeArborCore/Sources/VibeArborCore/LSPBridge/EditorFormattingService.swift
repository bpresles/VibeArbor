import Foundation
import VibeArborContracts

/// Result of formatting a document or organizing imports in the code editor.
public struct EditorFormatResult: Sendable, Equatable {
    public let formattedCode: String
    public let changed: Bool
    public let formatterUsed: String
    public let error: String?

    public init(
        formattedCode: String,
        changed: Bool,
        formatterUsed: String,
        error: String? = nil
    ) {
        self.formattedCode = formattedCode
        self.changed = changed
        self.formatterUsed = formatterUsed
        self.error = error
    }
}

/// Resolves and executes the active document formatter (`Auto`, `Biome`, `Prettier`, `ESLint`)
/// and Biome import organization strictly within the workspace sandbox.
public struct EditorFormattingService: Sendable {
    private static let biomeSupportedExtensions: Set<String> = [
        "js", "jsx", "mjs", "cjs",
        "ts", "tsx", "mts", "cts",
        "json", "jsonc", "css", "html",
    ]
    private static let prettierConfigNames: [String] = [
        ".prettierrc",
        ".prettierrc.json",
        ".prettierrc.yml",
        ".prettierrc.yaml",
        ".prettierrc.json5",
        ".prettierrc.js",
        ".prettierrc.cjs",
        ".prettierrc.mjs",
        "prettier.config.js",
        "prettier.config.cjs",
        "prettier.config.mjs",
    ]

    public let biomeEngine: any BiomeEngineProviding
    public let moduleCompiler: (any JSModuleCompiling)?

    public init(
        biomeEngine: any BiomeEngineProviding = NoOpBiomeEngine(),
        moduleCompiler: (any JSModuleCompiling)? = nil
    ) {
        self.biomeEngine = biomeEngine
        self.moduleCompiler = moduleCompiler
    }

    /// Resolves which formatter engine `.auto` selects for `(filePath, workspaceRoot)`.
    public func resolveFormatter(
        for filePath: String,
        workspaceRoot: String?,
        preference: EditorFormatterPreference
    ) -> EditorFormatterPreference {
        guard preference == .auto else {
            return preference
        }

        let root = Self.effectiveRoot(workspaceRoot: workspaceRoot, filePath: filePath)
        let sandbox = SandboxPolicy(sandboxRoot: root)
        let startDir = URL(fileURLWithPath: filePath).deletingLastPathComponent().path

        // 1. biome.json / biome.jsonc -> Biome
        if BiomeRunner.discoverBiomeConfigPath(from: startDir, sandbox: sandbox) != nil {
            return .biome
        }

        // 2. .prettierrc* / prettier.config.* / package.json#prettier -> Prettier v3
        if Self.hasPrettierConfig(from: startDir, sandbox: sandbox) {
            return .prettier
        }

        // 3. Fallback: Biome native (or Prettier for Markdown/YAML/SCSS/GraphQL that Biome core doesn't format here)
        let ext = URL(fileURLWithPath: filePath).pathExtension.lowercased()
        if biomeEngine.isAvailable && Self.biomeSupportedExtensions.contains(ext) {
            return .biome
        }
        if PrettierRunner.inferParser(for: filePath) != nil && !Self.biomeSupportedExtensions.contains(ext) {
            return .prettier
        }
        return .biome
    }

    public func formatDocument(
        content: String,
        filePath: String,
        workspaceRoot: String?,
        preference: EditorFormatterPreference = .auto
    ) -> EditorFormatResult {
        let resolved = resolveFormatter(
            for: filePath,
            workspaceRoot: workspaceRoot,
            preference: preference
        )
        let root = Self.effectiveRoot(workspaceRoot: workspaceRoot, filePath: filePath)
        let sandbox = SandboxPolicy(sandboxRoot: root)

        switch resolved {
        case .biome, .auto:
            let startDir = URL(fileURLWithPath: filePath).deletingLastPathComponent().path
            let configPath = BiomeRunner.discoverBiomeConfigPath(from: startDir, sandbox: sandbox)
            let res = biomeEngine.formatFile(
                source: content,
                filePath: filePath,
                configJSONOrPath: configPath
            )
            if let error = res.error, !error.isEmpty {
                // If user chose .auto and Biome FFI isn't available (e.g. macOS swift test), fall back to Prettier if available.
                if preference == .auto && !biomeEngine.isAvailable,
                   PrettierRunner.inferParser(for: filePath) != nil
                {
                    let prettierRes = PrettierRunner.shared.format(
                        source: content,
                        filePath: filePath,
                        workspaceRoot: root,
                        sandbox: sandbox,
                        moduleCompiler: moduleCompiler ?? NoOpJSModuleCompiler()
                    )
                    if case let .success(formatted) = prettierRes {
                        return EditorFormatResult(
                            formattedCode: formatted,
                            changed: formatted != content,
                            formatterUsed: "Prettier"
                        )
                    }
                }
                return EditorFormatResult(
                    formattedCode: content,
                    changed: false,
                    formatterUsed: "Biome",
                    error: error
                )
            }
            return EditorFormatResult(
                formattedCode: res.formattedCode,
                changed: res.changed,
                formatterUsed: "Biome"
            )

        case .prettier:
            switch PrettierRunner.shared.format(
                source: content,
                filePath: filePath,
                workspaceRoot: root,
                sandbox: sandbox,
                moduleCompiler: moduleCompiler ?? NoOpJSModuleCompiler()
            ) {
            case let .success(formatted):
                return EditorFormatResult(
                    formattedCode: formatted,
                    changed: formatted != content,
                    formatterUsed: "Prettier"
                )
            case let .failure(err):
                return EditorFormatResult(
                    formattedCode: content,
                    changed: false,
                    formatterUsed: "Prettier",
                    error: err.localizedDescription
                )
            }

        case .eslint:
            let res = ESLintRunner.fixSingleFile(
                source: content,
                filePath: filePath,
                cwd: root,
                sandbox: sandbox,
                moduleCompiler: moduleCompiler ?? NoOpJSModuleCompiler()
            )
            if let error = res.error, !error.isEmpty {
                return EditorFormatResult(
                    formattedCode: content,
                    changed: false,
                    formatterUsed: "ESLint",
                    error: error
                )
            }
            return EditorFormatResult(
                formattedCode: res.output,
                changed: res.changed,
                formatterUsed: "ESLint"
            )
        }
    }

    public func organizeImports(
        content: String,
        filePath: String,
        workspaceRoot: String?
    ) -> EditorFormatResult {
        let root = Self.effectiveRoot(workspaceRoot: workspaceRoot, filePath: filePath)
        let sandbox = SandboxPolicy(sandboxRoot: root)
        let startDir = URL(fileURLWithPath: filePath).deletingLastPathComponent().path
        let configPath = BiomeRunner.discoverBiomeConfigPath(from: startDir, sandbox: sandbox)

        let res = biomeEngine.organizeImports(
            source: content,
            filePath: filePath,
            configJSONOrPath: configPath
        )
        if let error = res.error, !error.isEmpty {
            return EditorFormatResult(
                formattedCode: content,
                changed: false,
                formatterUsed: "Biome",
                error: error
            )
        }
        return EditorFormatResult(
            formattedCode: res.formattedCode,
            changed: res.changed,
            formatterUsed: "Biome"
        )
    }

    // MARK: - Helpers

    private static func effectiveRoot(workspaceRoot: String?, filePath: String) -> String {
        if let workspaceRoot, !workspaceRoot.isEmpty {
            return workspaceRoot
        }
        return URL(fileURLWithPath: filePath).deletingLastPathComponent().path
    }

    private static func hasPrettierConfig(from startDir: String, sandbox: SandboxPolicy) -> Bool {
        guard case let .success(safeStart) = sandbox.resolvePath(startDir, relativeTo: startDir) else {
            return false
        }
        let fm = FileManager.default
        var current = safeStart
        while true {
            for name in prettierConfigNames {
                let candidate = (current as NSString).appendingPathComponent(name)
                if case let .success(safePath) = sandbox.resolvePath(candidate, relativeTo: current),
                   fm.fileExists(atPath: safePath)
                {
                    return true
                }
            }
            let pkgPath = (current as NSString).appendingPathComponent("package.json")
            if case let .success(safePkg) = sandbox.resolvePath(pkgPath, relativeTo: current),
               let data = fm.contents(atPath: safePkg),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               obj["prettier"] != nil
            {
                return true
            }
            if current == sandbox.resolvedRoot || current == "/" { break }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty { break }
            if parent != sandbox.resolvedRoot && !parent.hasPrefix(sandbox.resolvedRoot + "/") { break }
            current = parent
        }
        return false
    }
}
