import Foundation

/// Axis along which a split container divides its two child nodes.
public enum SplitDirection: String, Codable, Sendable, Equatable, CaseIterable {
    case row
    case column
}

/// Relative placement when inserting a new pane adjacent to an existing pane.
public enum SplitInsertionDirection: String, Codable, Sendable, Equatable, CaseIterable {
    case left
    case right
    case up
    case down
}

/// Kind of tool or content hosted inside a workspace pane.
public enum PaneKind: String, Codable, Sendable, Equatable, CaseIterable {
    case terminal
    case omp
    case editor
    case changes
    case gitHistory
    case browser
}

/// Metadata describing an individual pane instance within a workspace tab.
public struct PaneDescriptor: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let kind: PaneKind
    public let title: String
    public let terminalID: UUID?
    public let filePath: String?
    public let urlString: String?
    public let allowLAN: Bool

    public init(
        id: UUID = UUID(),
        kind: PaneKind,
        title: String,
        terminalID: UUID? = nil,
        filePath: String? = nil,
        urlString: String? = nil,
        allowLAN: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.terminalID = terminalID
        self.filePath = filePath
        self.urlString = urlString
        self.allowLAN = allowLAN
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case title
        case terminalID
        case filePath
        case urlString
        case allowLAN
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.kind = try container.decode(PaneKind.self, forKey: .kind)
        self.title = try container.decode(String.self, forKey: .title)
        self.terminalID = try container.decodeIfPresent(UUID.self, forKey: .terminalID)
        self.filePath = try container.decodeIfPresent(String.self, forKey: .filePath)
        self.urlString = try container.decodeIfPresent(String.self, forKey: .urlString)
        self.allowLAN = try container.decodeIfPresent(Bool.self, forKey: .allowLAN) ?? false
    }
}

/// Recursive binary split-tree representing the layout of panes inside a tab.
public indirect enum SplitNode: Codable, Sendable, Equatable {
    case pane(paneID: UUID)
    case split(direction: SplitDirection, ratio: Double, first: SplitNode, second: SplitNode)
}

/// Layout and pane descriptors for a single tab in either the main workspace or sidebar.
public struct WorkspaceTabState: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let title: String
    public let layout: SplitNode
    public let panes: [PaneDescriptor]

    public init(
        id: UUID = UUID(),
        title: String,
        layout: SplitNode,
        panes: [PaneDescriptor]
    ) {
        self.id = id
        self.title = title
        self.layout = layout
        self.panes = panes
    }
}

/// Persistent layout state for the auxiliary right-hand sidebar.
public struct SidebarLayoutState: Codable, Sendable, Equatable {
    public let open: Bool
    public let fullScreen: Bool
    public let activeTabID: UUID?
    public let tabs: [WorkspaceTabState]
    public let widthFraction: Double?

    public init(
        open: Bool = false,
        fullScreen: Bool = false,
        activeTabID: UUID? = nil,
        tabs: [WorkspaceTabState] = [],
        widthFraction: Double? = nil
    ) {
        self.open = open
        self.fullScreen = fullScreen
        self.activeTabID = activeTabID
        self.tabs = tabs
        self.widthFraction = widthFraction
    }

    private enum CodingKeys: String, CodingKey {
        case open
        case fullScreen
        case activeTabID
        case tabs
        case widthFraction
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.open = try container.decode(Bool.self, forKey: .open)
        self.fullScreen = try container.decode(Bool.self, forKey: .fullScreen)
        self.activeTabID = try container.decodeIfPresent(UUID.self, forKey: .activeTabID)
        self.tabs = try container.decode([WorkspaceTabState].self, forKey: .tabs)
        self.widthFraction = try container.decodeIfPresent(Double.self, forKey: .widthFraction)
    }
}

/// Complete multi-tab and sidebar layout state scoped to a workspace.
public struct WorkspaceLayoutState: Codable, Sendable, Equatable {
    public let workspaceID: UUID
    public let activeTabID: UUID?
    public let tabs: [WorkspaceTabState]
    public let sidebar: SidebarLayoutState

    public init(
        workspaceID: UUID,
        activeTabID: UUID? = nil,
        tabs: [WorkspaceTabState] = [],
        sidebar: SidebarLayoutState = SidebarLayoutState()
    ) {
        self.workspaceID = workspaceID
        self.activeTabID = activeTabID
        self.tabs = tabs
        self.sidebar = sidebar
    }
}

/// Identifies which workspace tab strip hosts a tab.
public enum WorkspaceTabZone: String, Codable, Sendable, Equatable {
    case main
    case sidebar
}

/// Transferable payload describing a tab being dragged within or across workspace zones.
public struct WorkspaceTabDragPayload: Codable, Sendable, Equatable {
    public let workspaceID: UUID
    public let tabID: UUID
    public let sourceZone: WorkspaceTabZone

    public init(workspaceID: UUID, tabID: UUID, sourceZone: WorkspaceTabZone) {
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.sourceZone = sourceZone
    }
}
