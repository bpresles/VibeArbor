import Foundation

/// Invocation payload passed to the headless WebKit `WASIHost`.
public struct WASIExecutionRequest: Codable, Sendable, Equatable {
    public let moduleName: String
    public let wasmBase64: String
    public let args: [String]
    public let env: [String: String]

    public init(
        moduleName: String,
        wasmBase64: String,
        args: [String] = [],
        env: [String: String] = [:]
    ) {
        self.moduleName = moduleName
        self.wasmBase64 = wasmBase64
        self.args = args
        self.env = env
    }
}

/// Output captured from a WASI module invocation inside `WASIHost`.
public struct WASIExecutionResult: Codable, Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let durationMs: Double

    public init(exitCode: Int32, stdout: String, stderr: String, durationMs: Double) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.durationMs = durationMs
    }
}

/// Package rewrite rule applied by the iPadOS `bun install` shim interceptor.
public struct BunShimRewrite: Codable, Sendable, Equatable {
    public let originalPackage: String
    public let replacementPackage: String
    public let reason: String
    public let usesWASIHost: Bool

    public init(
        originalPackage: String,
        replacementPackage: String,
        reason: String,
        usesWASIHost: Bool
    ) {
        self.originalPackage = originalPackage
        self.replacementPackage = replacementPackage
        self.reason = reason
        self.usesWASIHost = usesWASIHost
    }
}
