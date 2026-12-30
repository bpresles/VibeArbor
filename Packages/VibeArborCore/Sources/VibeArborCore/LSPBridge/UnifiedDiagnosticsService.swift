import Foundation
import VibeArborContracts

/// Multi-tier offline diagnostics pipeline combining:
/// - Tier 1: `oxc-parser` / JSON / YAML (`TypeScriptDiagnosticsService`) + native Biome v2.6.12 (`BiomeEngineProviding`)
/// - Tier 2: ESLint v10 (`ESLintRunner`, when `eslint.config.*` exists in the workspace and memory permits)
public struct UnifiedDiagnosticsService: Sendable {
    private static let biomeSupportedExtensions: Set<String> = [
        "js", "jsx", "mjs", "cjs",
        "ts", "tsx", "mts", "cts",
        "json", "jsonc", "css", "html",
    ]
    private static let eslintSupportedExtensions: Set<String> = [
        "js", "jsx", "mjs", "cjs",
        "ts", "tsx", "mts", "cts",
    ]

    public let typeScriptService: TypeScriptDiagnosticsService
    public let biomeEngine: any BiomeEngineProviding
    public let moduleCompiler: (any JSModuleCompiling)?

    public init(
        typeScriptService: TypeScriptDiagnosticsService = TypeScriptDiagnosticsService(),
        biomeEngine: any BiomeEngineProviding = NoOpBiomeEngine(),
        moduleCompiler: (any JSModuleCompiling)? = nil
    ) {
        self.typeScriptService = typeScriptService
        self.biomeEngine = biomeEngine
        self.moduleCompiler = moduleCompiler
    }

    /// Runs Tier 1 diagnostics (`oxc-parser`/JSON/YAML + native Biome) synchronously.
    public func analyzeTier1(
        filePath: String,
        content: String,
        workspaceRoot: String? = nil
    ) -> [EditorDiagnostic] {
        var collected = typeScriptService.analyze(filePath: filePath, content: content)
        let ext = URL(fileURLWithPath: filePath).pathExtension.lowercased()

        if biomeEngine.isAvailable && Self.biomeSupportedExtensions.contains(ext) {
            let root = Self.effectiveRoot(workspaceRoot: workspaceRoot, filePath: filePath)
            let sandbox = SandboxPolicy(sandboxRoot: root)
            let startDir = URL(fileURLWithPath: filePath).deletingLastPathComponent().path
            let configPath = BiomeRunner.discoverBiomeConfigPath(from: startDir, sandbox: sandbox)

            let biomeResult = biomeEngine.checkFile(
                source: content,
                filePath: filePath,
                configJSONOrPath: configPath,
                applyFixes: false,
                unsafeFixes: false
            )
            if biomeResult.error == nil {
                for diag in biomeResult.diagnostics {
                    let severity: EditorDiagnosticSeverity = switch diag.severity.lowercased() {
                    case "error": .error
                    case "warning": .warning
                    default: .info
                    }
                    let formattedMsg: String
                    if diag.rule.isEmpty || diag.rule == "biome" || diag.message.contains(diag.rule) {
                        formattedMsg = diag.message
                    } else {
                        formattedMsg = "\(diag.message) [\(diag.rule)]"
                    }
                    collected.append(
                        EditorDiagnostic(
                            filePath: filePath,
                            line: max(1, diag.line),
                            column: max(1, diag.column),
                            severity: severity,
                            message: formattedMsg,
                            source: "biome"
                        )
                    )
                }
            }
        }

        return Self.deduplicate(collected)
    }

    /// Checks whether an ESLint flat config (`eslint.config.*`) exists in `workspaceRoot`.
    public func hasESLintConfig(in workspaceRoot: String?) -> Bool {
        guard let workspaceRoot, !workspaceRoot.isEmpty else { return false }
        let sandbox = SandboxPolicy(sandboxRoot: workspaceRoot)
        return ESLintRunner.findFlatConfig(from: workspaceRoot, sandbox: sandbox) != nil
    }

    /// Runs Tier 2 ESLint single-file diagnostics when `eslint.config.*` exists and memory permits.
    public func analyzeTier2ESLint(
        filePath: String,
        content: String,
        workspaceRoot: String?,
        availableMemoryBytes: UInt64? = TypeScriptCheckerRunner.defaultAvailableMemoryBytes()
    ) -> [EditorDiagnostic] {
        let ext = URL(fileURLWithPath: filePath).pathExtension.lowercased()
        guard Self.eslintSupportedExtensions.contains(ext),
              let workspaceRoot,
              !workspaceRoot.isEmpty
        else {
            return []
        }
        let sandbox = SandboxPolicy(sandboxRoot: workspaceRoot)
        guard ESLintRunner.findFlatConfig(from: workspaceRoot, sandbox: sandbox) != nil else {
            return []
        }

        return ESLintRunner.lintSingleFile(
            source: content,
            filePath: filePath,
            cwd: workspaceRoot,
            sandbox: sandbox,
            moduleCompiler: moduleCompiler ?? NoOpJSModuleCompiler(),
            availableMemoryBytes: availableMemoryBytes
        )
    }

    /// Runs Tier 1 and (optionally) Tier 2 diagnostics and deduplicates across sources.
    public func analyzeAll(
        filePath: String,
        content: String,
        workspaceRoot: String? = nil,
        includeESLint: Bool = true,
        availableMemoryBytes: UInt64? = TypeScriptCheckerRunner.defaultAvailableMemoryBytes()
    ) -> [EditorDiagnostic] {
        var combined = analyzeTier1(filePath: filePath, content: content, workspaceRoot: workspaceRoot)
        if includeESLint {
            combined.append(
                contentsOf: analyzeTier2ESLint(
                    filePath: filePath,
                    content: content,
                    workspaceRoot: workspaceRoot,
                    availableMemoryBytes: availableMemoryBytes
                )
            )
        }
        return Self.deduplicate(combined)
    }

    /// Deduplicates diagnostics by `(filePath, line, normalizedMessage)`, prioritizing
    /// `tsc`/`oxc-parser` for syntax/types and `biome`/`eslint` for lint rules while preserving `source`.
    public static func deduplicate(_ diagnostics: [EditorDiagnostic]) -> [EditorDiagnostic] {
        struct DedupKey: Hashable {
            let filePath: String
            let line: Int
            let normalizedMessage: String
        }

        var bestByKey: [DedupKey: EditorDiagnostic] = [:]
        var orderedKeys: [DedupKey] = []

        for diag in diagnostics {
            let normPath = URL(fileURLWithPath: diag.filePath).standardizedFileURL.path
            let normMsg = normalizeMessage(diag.message)
            let key = DedupKey(filePath: normPath, line: max(1, diag.line), normalizedMessage: normMsg)

            if let existing = bestByKey[key] {
                if shouldReplace(existing: existing, with: diag) {
                    bestByKey[key] = diag
                }
            } else {
                bestByKey[key] = diag
                orderedKeys.append(key)
            }
        }

        return orderedKeys
            .compactMap { bestByKey[$0] }
            .sorted { lhs, rhs in
                if lhs.line != rhs.line { return lhs.line < rhs.line }
                if lhs.column != rhs.column { return lhs.column < rhs.column }
                let lSev = severityRank(lhs.severity)
                let rSev = severityRank(rhs.severity)
                if lSev != rSev { return lSev < rSev }
                if lhs.source != rhs.source { return lhs.source < rhs.source }
                return lhs.message < rhs.message
            }
    }

    // MARK: - Helpers

    public func searchWorkspace(
        rootPath: String,
        query: String,
        maxResults: Int = 100
    ) -> [WorkspaceSearchMatch] {
        typeScriptService.searchWorkspace(rootPath: rootPath, query: query, maxResults: maxResults)
    }

    public func completionResult(
        in content: String,
        cursorUTF16Offset: Int,
        filePath: String,
        workspaceRoot: String? = nil,
        explicitTrigger: Bool = false
    ) -> EditorCompletionResult {
        typeScriptService.completionResult(
            in: content,
            cursorUTF16Offset: cursorUTF16Offset,
            filePath: filePath,
            workspaceRoot: workspaceRoot,
            explicitTrigger: explicitTrigger
        )
    }

    private static func effectiveRoot(workspaceRoot: String?, filePath: String) -> String {
        if let workspaceRoot, !workspaceRoot.isEmpty {
            return workspaceRoot
        }
        return URL(fileURLWithPath: filePath).deletingLastPathComponent().path
    }

    private static func normalizeMessage(_ message: String) -> String {
        var text = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Strip trailing rule tag `[ruleName]` if present so equivalent messages across tools match.
        if let openBracket = text.lastIndex(of: "["), text.hasSuffix("]") {
            let prefix = text[..<openBracket].trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty {
                text = prefix
            }
        }
        while text.contains("  ") {
            text = text.replacingOccurrences(of: "  ", with: " ")
        }
        if text.hasSuffix(".") {
            text.removeLast()
        }
        return text
    }

    private static func shouldReplace(existing: EditorDiagnostic, with candidate: EditorDiagnostic) -> Bool {
        let existingRank = sourcePriority(existing.source)
        let candidateRank = sourcePriority(candidate.source)
        if candidateRank != existingRank {
            return candidateRank < existingRank
        }
        return severityRank(candidate.severity) < severityRank(existing.severity)
    }

    private static func sourcePriority(_ source: String) -> Int {
        switch source.lowercased() {
        case "tsc": return 1
        case "oxc-parser": return 2
        case "jsc-syntax", "json-parser", "yaml-scanner": return 3
        case "biome": return 4
        case "eslint": return 5
        default: return 6
        }
    }

    private static func severityRank(_ severity: EditorDiagnosticSeverity) -> Int {
        switch severity {
        case .error: return 0
        case .warning: return 1
        case .info: return 2
        }
    }
}
