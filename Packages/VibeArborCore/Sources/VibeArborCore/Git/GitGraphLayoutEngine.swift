import Foundation
import VibeArborContracts

/// Semantic kind of a graph lane segment rendered inside a commit row's Canvas.
public enum GitGraphSegmentKind: String, Sendable, Equatable {
    /// Lane continues vertically without branching or merging in this half-row.
    case passThrough
    /// Commit's primary (first) parent edge exiting downward (`y: 0.5 -> 1.0`).
    case toParent
    /// Duplicate lane converging into the commit node from above (`y: 0.0 -> 0.5`).
    case mergeFromAbove
    /// Merge commit's secondary (2nd, 3rd, ...) parent edge exiting downward (`y: 0.5 -> 1.0`).
    case branchOut
}

/// Directed edge segment inside either the upper (`0 -> 0.5`) or lower (`0.5 -> 1.0`) half of a graph row.
public struct GitGraphSegment: Sendable, Equatable {
    public let fromLane: Int
    public let toLane: Int
    public let colorIndex: Int
    public let kind: GitGraphSegmentKind

    public init(
        fromLane: Int,
        toLane: Int,
        colorIndex: Int,
        kind: GitGraphSegmentKind
    ) {
        self.fromLane = fromLane
        self.toLane = toLane
        self.colorIndex = colorIndex
        self.kind = kind
    }
}

/// Computed graph row corresponding to a single `GitCommitNode`.
public struct GitGraphRow: Identifiable, Sendable, Equatable {
    public var id: String { commit.oid }
    public let commit: GitCommitNode
    public let lane: Int
    public let colorIndex: Int
    public let isHead: Bool
    public let isMerge: Bool
    public let laneCount: Int
    public let incomingSegments: [GitGraphSegment]
    public let outgoingSegments: [GitGraphSegment]

    public init(
        commit: GitCommitNode,
        lane: Int,
        colorIndex: Int,
        isHead: Bool,
        isMerge: Bool,
        laneCount: Int,
        incomingSegments: [GitGraphSegment],
        outgoingSegments: [GitGraphSegment]
    ) {
        self.commit = commit
        self.lane = lane
        self.colorIndex = colorIndex
        self.isHead = isHead
        self.isMerge = isMerge
        self.laneCount = laneCount
        self.incomingSegments = incomingSegments
        self.outgoingSegments = outgoingSegments
    }
}

/// Complete graph layout output for a commit list.
public struct GitGraphLayoutResult: Sendable, Equatable {
    public let rows: [GitGraphRow]
    public let maxLanes: Int
    public let isFlatListMode: Bool

    public init(
        rows: [GitGraphRow],
        maxLanes: Int,
        isFlatListMode: Bool = false
    ) {
        self.rows = rows
        self.maxLanes = maxLanes
        self.isFlatListMode = isFlatListMode
    }
}

/// Pure Swift 6 deterministic `O(N × L)` lane layout engine for Git commit history graphs.
public enum GitGraphLayoutEngine: Sendable {
    public static let paletteSize = 8

    /// Computes deterministic lane indices, 8-color cyclic palette assignments, and half-row
    /// incoming/outgoing segments with trailing `nil` slot compaction.
    public static func layout(
        commits: [GitCommitNode],
        headOID: String? = nil
    ) -> GitGraphLayoutResult {
        guard !commits.isEmpty else {
            return GitGraphLayoutResult(rows: [], maxLanes: 0, isFlatListMode: false)
        }

        var activeLanes: [String?] = []
        var laneColors: [Int] = []
        var nextColorIndex = 0
        var rows: [GitGraphRow] = []
        rows.reserveCapacity(commits.count)
        var overallMaxLanes = 1

        func allocateColor() -> Int {
            let color = nextColorIndex % paletteSize
            nextColorIndex += 1
            return color
        }

        func firstFreeLaneOrAppend(expecting oid: String, color: Int) -> Int {
            if let freeIndex = activeLanes.firstIndex(where: { $0 == nil }) {
                activeLanes[freeIndex] = oid
                laneColors[freeIndex] = color
                return freeIndex
            }
            activeLanes.append(oid)
            laneColors.append(color)
            return activeLanes.count - 1
        }

        for commit in commits {
            let matchingIndices = activeLanes.indices.filter { activeLanes[$0] == commit.oid }
            let commitLane: Int
            let commitColor: Int
            var incomingSegments: [GitGraphSegment] = []

            if let primaryLane = matchingIndices.first {
                commitLane = primaryLane
                commitColor = laneColors[primaryLane]

                for index in activeLanes.indices {
                    guard activeLanes[index] != nil else { continue }
                    let color = laneColors[index]
                    if index == commitLane {
                        incomingSegments.append(
                            GitGraphSegment(
                                fromLane: index,
                                toLane: index,
                                colorIndex: color,
                                kind: .passThrough
                            )
                        )
                    } else if activeLanes[index] == commit.oid {
                        incomingSegments.append(
                            GitGraphSegment(
                                fromLane: index,
                                toLane: commitLane,
                                colorIndex: color,
                                kind: .mergeFromAbove
                            )
                        )
                        activeLanes[index] = nil
                    } else {
                        incomingSegments.append(
                            GitGraphSegment(
                                fromLane: index,
                                toLane: index,
                                colorIndex: color,
                                kind: .passThrough
                            )
                        )
                    }
                }
            } else {
                for index in activeLanes.indices where activeLanes[index] != nil {
                    incomingSegments.append(
                        GitGraphSegment(
                            fromLane: index,
                            toLane: index,
                            colorIndex: laneColors[index],
                            kind: .passThrough
                        )
                    )
                }

                let assignedColor = allocateColor()
                commitColor = assignedColor
                commitLane = firstFreeLaneOrAppend(expecting: commit.oid, color: assignedColor)
            }

            let incomingMaxLane = max(
                commitLane,
                incomingSegments.reduce(0) { max($0, max($1.fromLane, $1.toLane)) }
            )

            // Emit outgoing passThrough segments for all other still-active lanes before mutating parents.
            var outgoingSegments: [GitGraphSegment] = []
            for index in activeLanes.indices where index != commitLane && activeLanes[index] != nil {
                outgoingSegments.append(
                    GitGraphSegment(
                        fromLane: index,
                        toLane: index,
                        colorIndex: laneColors[index],
                        kind: .passThrough
                    )
                )
            }

            // Free commitLane before placing parents so existing-lane checks never collide with self.
            activeLanes[commitLane] = nil

            var seenParentOIDs = Set<String>()
            let uniqueParentOIDs = commit.parentOIDs.filter { seenParentOIDs.insert($0).inserted }

            if let primaryParent = uniqueParentOIDs.first {
                if let existingLane = activeLanes.firstIndex(where: { $0 == primaryParent }) {
                    outgoingSegments.append(
                        GitGraphSegment(
                            fromLane: commitLane,
                            toLane: existingLane,
                            colorIndex: commitColor,
                            kind: .toParent
                        )
                    )
                } else {
                    activeLanes[commitLane] = primaryParent
                    laneColors[commitLane] = commitColor
                    outgoingSegments.append(
                        GitGraphSegment(
                            fromLane: commitLane,
                            toLane: commitLane,
                            colorIndex: commitColor,
                            kind: .toParent
                        )
                    )
                }
            }

            for extraParent in uniqueParentOIDs.dropFirst() {
                if let existingLane = activeLanes.firstIndex(where: { $0 == extraParent }) {
                    outgoingSegments.append(
                        GitGraphSegment(
                            fromLane: commitLane,
                            toLane: existingLane,
                            colorIndex: laneColors[existingLane],
                            kind: .branchOut
                        )
                    )
                } else {
                    let branchColor = allocateColor()
                    let targetLane = firstFreeLaneOrAppend(expecting: extraParent, color: branchColor)
                    outgoingSegments.append(
                        GitGraphSegment(
                            fromLane: commitLane,
                            toLane: targetLane,
                            colorIndex: branchColor,
                            kind: .branchOut
                        )
                    )
                }
            }

            let outgoingMaxLane = max(
                commitLane,
                outgoingSegments.reduce(0) { max($0, max($1.fromLane, $1.toLane)) }
            )
            let rowLaneCount = max(1, max(incomingMaxLane, outgoingMaxLane) + 1)
            overallMaxLanes = max(overallMaxLanes, rowLaneCount)

            while let last = activeLanes.last, last == nil {
                activeLanes.removeLast()
                laneColors.removeLast()
            }

            let isHead = (headOID != nil && commit.oid == headOID)
                || commit.refs.contains(where: { $0.kind == .head })
            let isMerge = uniqueParentOIDs.count > 1

            rows.append(
                GitGraphRow(
                    commit: commit,
                    lane: commitLane,
                    colorIndex: commitColor,
                    isHead: isHead,
                    isMerge: isMerge,
                    laneCount: rowLaneCount,
                    incomingSegments: incomingSegments,
                    outgoingSegments: outgoingSegments
                )
            )
        }

        return GitGraphLayoutResult(
            rows: rows,
            maxLanes: overallMaxLanes,
            isFlatListMode: false
        )
    }

    /// Filters computed graph rows by search query and tag visibility.
    /// When `searchQuery` is non-empty, switches to flat-list mode (`isFlatListMode = true`)
    /// and clears lane/edge segments so no broken cross-row graph edges are drawn.
    public static func filterRows(
        _ result: GitGraphLayoutResult,
        searchQuery: String,
        showTags: Bool
    ) -> GitGraphLayoutResult {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        func sanitizedCommit(_ commit: GitCommitNode) -> GitCommitNode {
            guard !showTags else { return commit }
            let filteredRefs = commit.refs.filter { $0.kind != .tag }
            guard filteredRefs.count != commit.refs.count else { return commit }
            return GitCommitNode(
                oid: commit.oid,
                shortOID: commit.shortOID,
                parentOIDs: commit.parentOIDs,
                subject: commit.subject,
                body: commit.body,
                authorName: commit.authorName,
                authorEmail: commit.authorEmail,
                authorTimestamp: commit.authorTimestamp,
                committerTimestamp: commit.committerTimestamp,
                refs: filteredRefs
            )
        }

        if trimmed.isEmpty {
            guard !showTags else { return result }
            let updatedRows = result.rows.map { row in
                GitGraphRow(
                    commit: sanitizedCommit(row.commit),
                    lane: row.lane,
                    colorIndex: row.colorIndex,
                    isHead: row.isHead,
                    isMerge: row.isMerge,
                    laneCount: row.laneCount,
                    incomingSegments: row.incomingSegments,
                    outgoingSegments: row.outgoingSegments
                )
            }
            return GitGraphLayoutResult(
                rows: updatedRows,
                maxLanes: result.maxLanes,
                isFlatListMode: result.isFlatListMode
            )
        }

        let filteredRows: [GitGraphRow] = result.rows.compactMap { row in
            let commit = sanitizedCommit(row.commit)
            let matches = commit.subject.localizedCaseInsensitiveContains(trimmed)
                || commit.body.localizedCaseInsensitiveContains(trimmed)
                || commit.authorName.localizedCaseInsensitiveContains(trimmed)
                || commit.authorEmail.localizedCaseInsensitiveContains(trimmed)
                || commit.shortOID.localizedCaseInsensitiveContains(trimmed)
                || commit.oid.localizedCaseInsensitiveContains(trimmed)
                || commit.refs.contains(where: { $0.name.localizedCaseInsensitiveContains(trimmed) })
            guard matches else { return nil }
            return GitGraphRow(
                commit: commit,
                lane: 0,
                colorIndex: row.colorIndex,
                isHead: row.isHead,
                isMerge: row.isMerge,
                laneCount: 1,
                incomingSegments: [],
                outgoingSegments: []
            )
        }

        return GitGraphLayoutResult(
            rows: filteredRows,
            maxLanes: filteredRows.isEmpty ? 0 : 1,
            isFlatListMode: true
        )
    }

    /// Convenience overload filtering an array of `GitGraphRow` directly.
    public static func filterRows(
        _ rows: [GitGraphRow],
        searchQuery: String,
        showTags: Bool
    ) -> GitGraphLayoutResult {
        let maxLanes = rows.map(\.laneCount).max() ?? 0
        return filterRows(
            GitGraphLayoutResult(rows: rows, maxLanes: maxLanes, isFlatListMode: false),
            searchQuery: searchQuery,
            showTags: showTags
        )
    }
}
