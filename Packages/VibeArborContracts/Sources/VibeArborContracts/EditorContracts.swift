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

/// Classification of a file opened in the code editor pane.
public enum EditorFileKind: String, Codable, Sendable, Equatable, CaseIterable {
    case text
    case image
    case svg
    case video
    case audio
    case pdf
    case binary
}

/// State of an open file tab inside the code editor pane.
public struct EditorTabModel: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let filePath: String
    public let displayName: String
    public let isDirty: Bool
    public let cursorLine: Int
    public let fileKind: EditorFileKind

    public init(
        id: UUID = UUID(),
        filePath: String,
        displayName: String,
        isDirty: Bool = false,
        cursorLine: Int = 1,
        fileKind: EditorFileKind = .text
    ) {
        self.id = id
        self.filePath = filePath
        self.displayName = displayName
        self.isDirty = isDirty
        self.cursorLine = cursorLine
        self.fileKind = fileKind
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case filePath
        case displayName
        case isDirty
        case cursorLine
        case fileKind
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        filePath = try container.decode(String.self, forKey: .filePath)
        displayName = try container.decode(String.self, forKey: .displayName)
        isDirty = try container.decodeIfPresent(Bool.self, forKey: .isDirty) ?? false
        cursorLine = try container.decodeIfPresent(Int.self, forKey: .cursorLine) ?? 1
        fileKind = try container.decodeIfPresent(EditorFileKind.self, forKey: .fileKind) ?? .text
    }

    public var isMediaOnly: Bool {
        fileKind != .text && fileKind != .svg
    }

    public var supportsTextEditing: Bool {
        !isMediaOnly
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
