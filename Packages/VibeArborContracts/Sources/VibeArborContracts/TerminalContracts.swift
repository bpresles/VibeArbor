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

/// Configuration payload for presenting an interactive terminal pager (`less`/`more` or Git auto-pager).
public struct ShellPagerRequest: Codable, Sendable, Equatable {
    public let content: String
    public let title: String
    public let quitIfOneScreen: Bool
    public let rawControlChars: Bool
    public let showLineNumbers: Bool
    public let chopLongLines: Bool
    public let ignoreCase: Bool
    public let smartCase: Bool
    public let noInit: Bool
    public let quitAtEOF: Bool
    public let initialLine: Int?
    public let startAtEnd: Bool
    public let initialSearch: String?

    public init(
        content: String,
        title: String = "",
        quitIfOneScreen: Bool = false,
        rawControlChars: Bool = true,
        showLineNumbers: Bool = false,
        chopLongLines: Bool = false,
        ignoreCase: Bool = false,
        smartCase: Bool = false,
        noInit: Bool = false,
        quitAtEOF: Bool = false,
        initialLine: Int? = nil,
        startAtEnd: Bool = false,
        initialSearch: String? = nil
    ) {
        self.content = content
        self.title = title
        self.quitIfOneScreen = quitIfOneScreen
        self.rawControlChars = rawControlChars
        self.showLineNumbers = showLineNumbers
        self.chopLongLines = chopLongLines
        self.ignoreCase = ignoreCase
        self.smartCase = smartCase
        self.noInit = noInit
        self.quitAtEOF = quitAtEOF
        self.initialLine = initialLine
        self.startAtEnd = startAtEnd
        self.initialSearch = initialSearch
    }
}

/// Result of evaluating a command in the embedded Rust shell.
public struct ShellExecutionResult: Codable, Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let updatedCwd: String
    public let pagerRequest: ShellPagerRequest?

    public init(
        exitCode: Int32,
        stdout: String,
        stderr: String,
        updatedCwd: String,
        pagerRequest: ShellPagerRequest? = nil
    ) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.updatedCwd = updatedCwd
        self.pagerRequest = pagerRequest
    }
}
