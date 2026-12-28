import Foundation

/// Severity level for an editor diagnostic message.
public enum EditorDiagnosticSeverity: String, Codable, Sendable, Equatable, CaseIterable {
    case error
    case warning
    case info
}

/// Diagnostic annotation (lint, compiler, or LSP issue) attached to a source file location.
public struct EditorDiagnostic: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let filePath: String
    public let line: Int
    public let column: Int
    public let severity: EditorDiagnosticSeverity
    public let message: String
    public let source: String

    public init(
        id: UUID = UUID(),
        filePath: String,
        line: Int,
        column: Int,
        severity: EditorDiagnosticSeverity,
        message: String,
        source: String
    ) {
        self.id = id
        self.filePath = filePath
        self.line = line
        self.column = column
        self.severity = severity
        self.message = message
        self.source = source
    }
}

/// Autocomplete suggestion item surfaced in the code editor.
public struct EditorCompletionItem: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let label: String
    public let insertText: String
    public let detail: String
    public let kind: String

    public init(
        id: String,
        label: String,
        insertText: String,
        detail: String,
        kind: String
    ) {
        self.id = id
        self.label = label
        self.insertText = insertText
        self.detail = detail
        self.kind = kind
    }
}

/// State of an open file tab inside the code editor pane.
public struct EditorTabModel: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let filePath: String
    public let displayName: String
    public let isDirty: Bool
    public let cursorLine: Int

    public init(
        id: UUID = UUID(),
        filePath: String,
        displayName: String,
        isDirty: Bool = false,
        cursorLine: Int = 1
    ) {
        self.id = id
        self.filePath = filePath
        self.displayName = displayName
        self.isDirty = isDirty
        self.cursorLine = cursorLine
    }
}

/// Single line match returned by workspace-wide text search.
public struct WorkspaceSearchMatch: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let filePath: String
    public let line: Int
    public let preview: String

    public init(
        id: UUID = UUID(),
        filePath: String,
        line: Int,
        preview: String
    ) {
        self.id = id
        self.filePath = filePath
        self.line = line
        self.preview = preview
    }
}
