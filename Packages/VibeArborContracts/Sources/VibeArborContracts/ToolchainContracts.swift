import Foundation

/// Out-of-process `ExtensionKit` worker kinds managed by `ProcessBroker`.
public enum WorkerKind: String, Codable, Sendable, CaseIterable {
    case bun
    case agent
    case git
}

/// Execution substrate for a registered toolchain or command provider.
public enum ExecutionBackend: Codable, Sendable, Equatable {
    case extensionWorker(WorkerKind)
    case inProcessBuiltin
    case wasiWebKitWorker
}

/// Contract implemented by built-in and post-MVP (e.g. WASI Rust) toolchains.
public protocol ToolchainProvider: Sendable {
    var id: String { get }
    var version: String { get }
    var exposedCommands: [String] { get }
    var backend: ExecutionBackend { get }
}

/// Serializable descriptor conforming to `ToolchainProvider`.
public struct ToolchainDescriptor: ToolchainProvider, Codable, Sendable, Equatable {
    public let id: String
    public let version: String
    public let exposedCommands: [String]
    public let backend: ExecutionBackend

    public init(
        id: String,
        version: String,
        exposedCommands: [String],
        backend: ExecutionBackend
    ) {
        self.id = id
        self.version = version
        self.exposedCommands = exposedCommands
        self.backend = backend
    }
}
