import Foundation

/// Severity level of a JavaScript console or runtime exception message from an embedded browser pane.
public enum BrowserConsoleLevel: String, Codable, Sendable, Equatable, CaseIterable {
    case log
    case info
    case warn
    case error
    case exception

    public var badgeText: String {
        switch self {
        case .log:
            return "LOG"
        case .info:
            return "INFO"
        case .warn:
            return "WARN"
        case .error:
            return "ERR"
        case .exception:
            return "EXC"
        }
    }
}

/// Structured JavaScript console or exception entry captured from a browser pane.
public struct BrowserConsoleEntry: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let level: BrowserConsoleLevel
    public let message: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        level: BrowserConsoleLevel,
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.message = message
    }
}

/// Transport mechanism observed in the embedded browser network inspector.
public enum BrowserNetworkKind: String, Codable, Sendable, Equatable, CaseIterable {
    case fetch
    case xhr
    case websocket
}

/// Captured network request/response summary from a browser pane.
public struct BrowserNetworkEntry: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let kind: BrowserNetworkKind
    public let method: String
    public let url: String
    public let statusCode: Int?
    public let durationMs: Int?
    public let requestBodyPreview: String?
    public let responsePreview: String?
    public let errorMessage: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        kind: BrowserNetworkKind,
        method: String,
        url: String,
        statusCode: Int? = nil,
        durationMs: Int? = nil,
        requestBodyPreview: String? = nil,
        responsePreview: String? = nil,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.method = method
        self.url = url
        self.statusCode = statusCode
        self.durationMs = durationMs
        self.requestBodyPreview = requestBodyPreview
        self.responsePreview = responsePreview
        self.errorMessage = errorMessage
    }
}

/// Responsive viewport preset for previewing local web apps inside a browser pane.
public enum ResponsiveViewportPreset: String, Codable, Sendable, CaseIterable, Identifiable, Equatable {
    case auto
    case iPhone
    case iPadSplit
    case desktop

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto:
            return "Auto"
        case .iPhone:
            return "iPhone"
        case .iPadSplit:
            return "iPad Split"
        case .desktop:
            return "Desktop"
        }
    }

    public var width: Double? {
        switch self {
        case .auto:
            return nil
        case .iPhone:
            return 390
        case .iPadSplit:
            return 504
        case .desktop:
            return 1280
        }
    }

    public var height: Double? {
        switch self {
        case .auto:
            return nil
        case .iPhone:
            return 844
        case .iPadSplit:
            return 1024
        case .desktop:
            return 800
        }
    }
}

/// Lightweight summary of an active browser pane for workspace/sidebar coordination.
public struct BrowserPaneSummary: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID { paneID }
    public let paneID: UUID
    public let workspaceID: UUID
    public let title: String
    public let currentURL: String?
    public let allowLAN: Bool

    public init(
        paneID: UUID,
        workspaceID: UUID,
        title: String,
        currentURL: String? = nil,
        allowLAN: Bool = false
    ) {
        self.paneID = paneID
        self.workspaceID = workspaceID
        self.title = title
        self.currentURL = currentURL
        self.allowLAN = allowLAN
    }
}
