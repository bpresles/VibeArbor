import Foundation

/// Diagnostic item emitted by the native Biome v2.6.12 FFI engine.
public struct BiomeDiagnosticPayload: Codable, Sendable, Equatable {
    public let filePath: String?
    public let line: Int
    public let column: Int
    public let severity: String
    public let rule: String
    public let message: String
    public let category: String

    public init(
        filePath: String? = nil,
        line: Int,
        column: Int,
        severity: String,
        rule: String,
        message: String,
        category: String
    ) {
        self.filePath = filePath
        self.line = line
        self.column = column
        self.severity = severity
        self.rule = rule
        self.message = message
        self.category = category
    }
}

/// Result returned by `BiomeEngineProviding.checkFile(...)`.
public struct BiomeCheckFileResult: Codable, Sendable, Equatable {
    public let formattedCode: String
    public let changed: Bool
    public let diagnostics: [BiomeDiagnosticPayload]
    public let fixedCount: Int
    public let error: String?

    public init(
        formattedCode: String,
        changed: Bool,
        diagnostics: [BiomeDiagnosticPayload] = [],
        fixedCount: Int = 0,
        error: String? = nil
    ) {
        self.formattedCode = formattedCode
        self.changed = changed
        self.diagnostics = diagnostics
        self.fixedCount = fixedCount
        self.error = error
    }
}

/// Result returned by `BiomeEngineProviding.formatFile(...)` and `organizeImports(...)`.
public struct BiomeTransformFileResult: Codable, Sendable, Equatable {
    public let formattedCode: String
    public let changed: Bool
    public let error: String?

    public init(
        formattedCode: String,
        changed: Bool,
        error: String? = nil
    ) {
        self.formattedCode = formattedCode
        self.changed = changed
        self.error = error
    }
}

/// Options passed to `BiomeEngineProviding.checkProject(...)`.
public struct BiomeCheckProjectOptions: Codable, Sendable, Equatable {
    public let mode: String
    public let paths: [String]?
    public let write: Bool
    public let unsafe: Bool
    public let diagnosticLevel: String?
    public let configPath: String?

    public init(
        mode: String = "check",
        paths: [String]? = nil,
        write: Bool = false,
        unsafe: Bool = false,
        diagnosticLevel: String? = nil,
        configPath: String? = nil
    ) {
        self.mode = mode
        self.paths = paths
        self.write = write
        self.unsafe = unsafe
        self.diagnosticLevel = diagnosticLevel
        self.configPath = configPath
    }
}

/// Result returned by `BiomeEngineProviding.checkProject(...)`.
public struct BiomeCheckProjectResult: Codable, Sendable, Equatable {
    public let checkedFiles: Int
    public let changedFiles: Int
    public let errorCount: Int
    public let warningCount: Int
    public let diagnostics: [BiomeDiagnosticPayload]
    public let changedPaths: [String]
    public let error: String?

    public init(
        checkedFiles: Int = 0,
        changedFiles: Int = 0,
        errorCount: Int = 0,
        warningCount: Int = 0,
        diagnostics: [BiomeDiagnosticPayload] = [],
        changedPaths: [String] = [],
        error: String? = nil
    ) {
        self.checkedFiles = checkedFiles
        self.changedFiles = changedFiles
        self.errorCount = errorCount
        self.warningCount = warningCount
        self.diagnostics = diagnostics
        self.changedPaths = changedPaths
        self.error = error
    }
}

/// Protocol abstracting the native Biome v2.6.12 FFI engine (`VibeArborBiome.xcframework`).
public protocol BiomeEngineProviding: Sendable {
    var isAvailable: Bool { get }
    var version: String { get }

    func checkFile(
        source: String,
        filePath: String,
        configJSONOrPath: String?,
        applyFixes: Bool,
        unsafeFixes: Bool
    ) -> BiomeCheckFileResult

    func formatFile(
        source: String,
        filePath: String,
        configJSONOrPath: String?
    ) -> BiomeTransformFileResult

    func organizeImports(
        source: String,
        filePath: String,
        configJSONOrPath: String?
    ) -> BiomeTransformFileResult

    func checkProject(
        rootDir: String,
        options: BiomeCheckProjectOptions
    ) -> BiomeCheckProjectResult
}

public extension BiomeEngineProviding {
    var isAvailable: Bool { true }
}

/// Safe fallback used in macOS `swift test` and extension targets that do not link `VibeArborBiome.xcframework`.
public struct NoOpBiomeEngine: BiomeEngineProviding {
    public static let unavailableMessage =
        "Native Biome engine (VibeArborBiome.xcframework) is only linked in the VibeArborApp host runtime."

    public var isAvailable: Bool { false }
    public var version: String { "2.6.12-vibearbor-native" }

    public init() {}

    public func checkFile(
        source: String,
        filePath: String,
        configJSONOrPath: String?,
        applyFixes: Bool,
        unsafeFixes: Bool
    ) -> BiomeCheckFileResult {
        BiomeCheckFileResult(
            formattedCode: source,
            changed: false,
            diagnostics: [],
            fixedCount: 0,
            error: Self.unavailableMessage
        )
    }

    public func formatFile(
        source: String,
        filePath: String,
        configJSONOrPath: String?
    ) -> BiomeTransformFileResult {
        BiomeTransformFileResult(
            formattedCode: source,
            changed: false,
            error: Self.unavailableMessage
        )
    }

    public func organizeImports(
        source: String,
        filePath: String,
        configJSONOrPath: String?
    ) -> BiomeTransformFileResult {
        BiomeTransformFileResult(
            formattedCode: source,
            changed: false,
            error: Self.unavailableMessage
        )
    }

    public func checkProject(
        rootDir: String,
        options: BiomeCheckProjectOptions
    ) -> BiomeCheckProjectResult {
        BiomeCheckProjectResult(error: Self.unavailableMessage)
    }
}
