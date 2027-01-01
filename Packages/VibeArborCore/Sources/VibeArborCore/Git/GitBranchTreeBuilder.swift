import Foundation
import VibeArborContracts

/// Classification of a node in the hierarchical Git branch/tag tree.
public enum GitBranchTreeNodeKind: String, Codable, Sendable, Equatable {
    case group
    case branch
    case tag
}

/// Node in a collapsible hierarchical Git ref tree (`Local`, `Remotes/<remote>`, `Tags`).
public struct GitBranchTreeNode: Identifiable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let kind: GitBranchTreeNodeKind
    public let refItem: GitRefItem?
    public let children: [GitBranchTreeNode]

    public var isGroup: Bool { kind == .group }

    public init(
        id: String,
        displayName: String,
        kind: GitBranchTreeNodeKind,
        refItem: GitRefItem? = nil,
        children: [GitBranchTreeNode] = []
    ) {
        self.id = id
        self.displayName = displayName
        self.kind = kind
        self.refItem = refItem
        self.children = children
    }
}

/// Flattened row rendered by `GitHistoryPaneView`'s branch tree sidebar.
public struct FlattenedBranchTreeRow: Identifiable, Sendable, Equatable {
    public var id: String { node.id }
    public let node: GitBranchTreeNode
    public let depth: Int
    public let isExpanded: Bool
    public let ancestorContinuations: [Bool]

    public init(
        node: GitBranchTreeNode,
        depth: Int,
        isExpanded: Bool,
        ancestorContinuations: [Bool]
    ) {
        self.node = node
        self.depth = depth
        self.isExpanded = isExpanded
        self.ancestorContinuations = ancestorContinuations
    }
}

/// Pure Swift 6 hierarchical branch/tag tree builder and flattener following `WorktreeFileTreeEngine` conventions.
public enum GitBranchTreeBuilder: Sendable {
    public static let localGroupID = "group:local"
    public static let remotesGroupID = "group:remotes"
    public static let tagsGroupID = "group:tags"

    private final class MutableBranchNode {
        let id: String
        let displayName: String
        let kind: GitBranchTreeNodeKind
        var refItem: GitRefItem?
        var children: [String: MutableBranchNode] = [:]

        init(
            id: String,
            displayName: String,
            kind: GitBranchTreeNodeKind,
            refItem: GitRefItem? = nil
        ) {
            self.id = id
            self.displayName = displayName
            self.kind = kind
            self.refItem = refItem
        }

        func toImmutable() -> GitBranchTreeNode {
            let sortedChildren = children.values
                .map { $0.toImmutable() }
                .sorted { lhs, rhs in
                    if lhs.isGroup != rhs.isGroup {
                        return lhs.isGroup && !rhs.isGroup
                    }
                    let cmp = lhs.displayName.localizedStandardCompare(rhs.displayName)
                    if cmp != .orderedSame {
                        return cmp == .orderedAscending
                    }
                    return lhs.id < rhs.id
                }
            return GitBranchTreeNode(
                id: id,
                displayName: displayName,
                kind: kind,
                refItem: refItem,
                children: sortedChildren
            )
        }
    }

    /// Builds top-level `Local`, `Remotes/<remote>`, and optional `Tags` groups with `/` path nesting.
    public static func buildTree(
        from refs: [GitRefItem],
        showTags: Bool = true
    ) -> [GitBranchTreeNode] {
        let localRoot = MutableBranchNode(id: localGroupID, displayName: "Local", kind: .group)
        let remotesRoot = MutableBranchNode(id: remotesGroupID, displayName: "Remotes", kind: .group)
        let tagsRoot = MutableBranchNode(id: tagsGroupID, displayName: "Tags", kind: .group)

        for ref in refs {
            switch ref.kind {
            case .head:
                continue

            case .localBranch:
                let parts = pathSegments(ref.name)
                insert(
                    segments: parts,
                    ref: ref,
                    leafKind: .branch,
                    parentGroupID: localGroupID,
                    into: localRoot
                )

            case .remoteBranch:
                let (remoteName, branchSegments) = splitRemoteAndBranch(ref)
                let remoteID = "\(remotesGroupID)/\(remoteName)"
                let remoteGroup: MutableBranchNode
                if let existing = remotesRoot.children[remoteID] {
                    remoteGroup = existing
                } else {
                    let created = MutableBranchNode(id: remoteID, displayName: remoteName, kind: .group)
                    remotesRoot.children[remoteID] = created
                    remoteGroup = created
                }
                insert(
                    segments: branchSegments,
                    ref: ref,
                    leafKind: .branch,
                    parentGroupID: remoteID,
                    into: remoteGroup
                )

            case .tag:
                guard showTags else { continue }
                let parts = pathSegments(ref.name)
                insert(
                    segments: parts,
                    ref: ref,
                    leafKind: .tag,
                    parentGroupID: tagsGroupID,
                    into: tagsRoot
                )
            }
        }

        var result: [GitBranchTreeNode] = []
        if !localRoot.children.isEmpty {
            result.append(localRoot.toImmutable())
        }
        if !remotesRoot.children.isEmpty {
            result.append(remotesRoot.toImmutable())
        }
        if showTags && !tagsRoot.children.isEmpty {
            result.append(tagsRoot.toImmutable())
        }
        return result
    }

    /// Default group IDs to expand on initial branch sidebar presentation.
    public static func defaultExpandedGroupIDs(from nodes: [GitBranchTreeNode]) -> Set<String> {
        var ids: Set<String> = []
        for node in nodes where node.isGroup {
            ids.insert(node.id)
            if node.id == remotesGroupID, let firstRemote = node.children.first, firstRemote.isGroup {
                ids.insert(firstRemote.id)
            }
        }
        return ids
    }

    /// Flattens the branch tree respecting `expandedIDs`, or force-expanding matching ancestors when `searchQuery` is non-empty.
    public static func flatten(
        nodes: [GitBranchTreeNode],
        expandedIDs: Set<String>,
        searchQuery: String = ""
    ) -> [FlattenedBranchTreeRow] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows: [FlattenedBranchTreeRow] = []

        if trimmed.isEmpty {
            appendFlattened(
                nodes: nodes,
                depth: 0,
                ancestorContinuations: [],
                expandedIDs: expandedIDs,
                forceExpandAll: false,
                into: &rows
            )
            return rows
        }

        let filtered = filterTree(nodes: nodes, query: trimmed)
        appendFlattened(
            nodes: filtered,
            depth: 0,
            ancestorContinuations: [],
            expandedIDs: expandedIDs,
            forceExpandAll: true,
            into: &rows
        )
        return rows
    }

    // MARK: - Private Helpers

    private static func pathSegments(_ rawName: String) -> [String] {
        let segments = rawName.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return segments.isEmpty ? [rawName] : segments
    }

    private static func splitRemoteAndBranch(_ ref: GitRefItem) -> (remote: String, branchSegments: [String]) {
        if let remoteName = ref.remoteName, !remoteName.isEmpty {
            let prefix = remoteName + "/"
            let remainder = ref.name.hasPrefix(prefix)
                ? String(ref.name.dropFirst(prefix.count))
                : ref.name
            return (remoteName, pathSegments(remainder))
        }

        let segments = pathSegments(ref.name)
        if segments.count >= 2 {
            return (segments[0], Array(segments.dropFirst()))
        }
        return ("origin", segments)
    }

    private static func insert(
        segments: [String],
        ref: GitRefItem,
        leafKind: GitBranchTreeNodeKind,
        parentGroupID: String,
        into root: MutableBranchNode
    ) {
        var current = root
        var groupPrefix = parentGroupID

        for (index, segment) in segments.enumerated() {
            let isLast = index == segments.count - 1
            if isLast {
                let leafID = "ref:\(ref.fullName)"
                current.children[leafID] = MutableBranchNode(
                    id: leafID,
                    displayName: segment,
                    kind: leafKind,
                    refItem: ref
                )
            } else {
                groupPrefix += "/\(segment)"
                if let existing = current.children[groupPrefix] {
                    current = existing
                } else {
                    let group = MutableBranchNode(
                        id: groupPrefix,
                        displayName: segment,
                        kind: .group
                    )
                    current.children[groupPrefix] = group
                    current = group
                }
            }
        }
    }

    private static func filterTree(
        nodes: [GitBranchTreeNode],
        query: String
    ) -> [GitBranchTreeNode] {
        var result: [GitBranchTreeNode] = []
        for node in nodes {
            let selfMatches = node.displayName.localizedCaseInsensitiveContains(query)
                || (node.refItem?.name.localizedCaseInsensitiveContains(query) == true)
                || (node.refItem?.fullName.localizedCaseInsensitiveContains(query) == true)
                || (node.refItem?.shortOID.localizedCaseInsensitiveContains(query) == true)

            if node.isGroup {
                let matchingChildren = filterTree(nodes: node.children, query: query)
                if !matchingChildren.isEmpty {
                    result.append(
                        GitBranchTreeNode(
                            id: node.id,
                            displayName: node.displayName,
                            kind: .group,
                            refItem: node.refItem,
                            children: matchingChildren
                        )
                    )
                } else if selfMatches && !node.children.isEmpty {
                    result.append(node)
                }
            } else if selfMatches {
                result.append(node)
            }
        }
        return result
    }

    private static func appendFlattened(
        nodes: [GitBranchTreeNode],
        depth: Int,
        ancestorContinuations: [Bool],
        expandedIDs: Set<String>,
        forceExpandAll: Bool,
        into rows: inout [FlattenedBranchTreeRow]
    ) {
        for (index, node) in nodes.enumerated() {
            let hasNextSibling = index < nodes.count - 1
            let isExpanded = node.isGroup && (forceExpandAll || expandedIDs.contains(node.id))

            rows.append(
                FlattenedBranchTreeRow(
                    node: node,
                    depth: depth,
                    isExpanded: isExpanded,
                    ancestorContinuations: ancestorContinuations
                )
            )

            if isExpanded, !node.children.isEmpty {
                appendFlattened(
                    nodes: node.children,
                    depth: depth + 1,
                    ancestorContinuations: ancestorContinuations + [hasNextSibling],
                    expandedIDs: expandedIDs,
                    forceExpandAll: forceExpandAll,
                    into: &rows
                )
            }
        }
    }
}
