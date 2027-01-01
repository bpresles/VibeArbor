import CoreTransferable
import UniformTypeIdentifiers
import VibeArborContracts

extension UTType {
    /// Custom exported UTType for dragging workspace tabs within and across tab strips.
    public static let vibearborWorkspaceTab = UTType(exportedAs: "app.vibearbor.ios.workspace-tab")
}

/// Non-retroactive `Transferable` wrapper around `WorkspaceTabDragPayload` for bidirectional tab drag & drop.
public struct WorkspaceTabTransferItem: Codable, Sendable, Equatable, Transferable {
    public let payload: WorkspaceTabDragPayload

    public init(payload: WorkspaceTabDragPayload) {
        self.payload = payload
    }

    public static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .vibearborWorkspaceTab)
    }
}
