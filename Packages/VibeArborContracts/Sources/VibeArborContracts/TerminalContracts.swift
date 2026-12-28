import Foundation

/// Terminal viewport dimensions in character cells.
public struct TerminalSize: Codable, Sendable, Equatable {
    public let cols: UInt16
    public let rows: UInt16

    public init(cols: UInt16, rows: UInt16) {
        self.cols = cols
        self.rows = rows
    }
}

/// Result of evaluating a command in the embedded Rust shell.
public struct ShellExecutionResult: Codable, Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let updatedCwd: String

    public init(exitCode: Int32, stdout: String, stderr: String, updatedCwd: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.updatedCwd = updatedCwd
    }
}
