import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("GitGraphLayoutEngine")
struct GitGraphLayoutEngineTests {
    private func makeCommit(
        _ oid: String,
        parents: [String] = [],
        subject: String? = nil,
        author: String = "Alice",
        refs: [GitRefBadge] = []
    ) -> GitCommitNode {
        GitCommitNode(
            oid: oid,
            shortOID: String(oid.prefix(7)),
            parentOIDs: parents,
            subject: subject ?? "Commit \(oid)",
            body: "",
            authorName: author,
            authorEmail: "alice@example.com",
            authorTimestamp: 1_700_000_000,
            committerTimestamp: 1_700_000_000,
            refs: refs
        )
    }

    @Test("Empty commit list returns empty layout with 0 lanes")
    func emptyCommits() {
        let result = GitGraphLayoutEngine.layout(commits: [], headOID: nil)
        #expect(result.rows.isEmpty)
        #expect(result.maxLanes == 0)
        #expect(result.isFlatListMode == false)
    }

    @Test("Linear history stays on lane 0 with passThrough and toParent segments")
    func linearHistory() {
        let commits = [
            makeCommit("c3", parents: ["c2"]),
            makeCommit("c2", parents: ["c1"]),
            makeCommit("c1", parents: []),
        ]

        let result = GitGraphLayoutEngine.layout(commits: commits, headOID: "c3")
        #expect(result.maxLanes == 1)
        #expect(result.rows.count == 3)
        #expect(result.rows.allSatisfy { $0.lane == 0 && $0.colorIndex == 0 })
        #expect(result.rows[0].isHead == true)
        #expect(result.rows[0].incomingSegments.isEmpty)
        #expect(result.rows[0].outgoingSegments == [
            GitGraphSegment(fromLane: 0, toLane: 0, colorIndex: 0, kind: .toParent),
        ])
        #expect(result.rows[1].incomingSegments == [
            GitGraphSegment(fromLane: 0, toLane: 0, colorIndex: 0, kind: .passThrough),
        ])
        #expect(result.rows[1].outgoingSegments == [
            GitGraphSegment(fromLane: 0, toLane: 0, colorIndex: 0, kind: .toParent),
        ])
        #expect(result.rows[2].incomingSegments == [
            GitGraphSegment(fromLane: 0, toLane: 0, colorIndex: 0, kind: .passThrough),
        ])
        #expect(result.rows[2].outgoingSegments.isEmpty)
    }

    @Test("Branch and merge allocates branchOut lane and converges cleanly")
    func branchAndMerge() {
        // m1 merges b1 (parent1=c2, parent2=b1), then b1 (parent=c1), c2 (parent=c1), c1 (root)
        let commits = [
            makeCommit("m1", parents: ["c2", "b1"]),
            makeCommit("b1", parents: ["c1"]),
            makeCommit("c2", parents: ["c1"]),
            makeCommit("c1", parents: []),
        ]

        let result = GitGraphLayoutEngine.layout(commits: commits, headOID: "m1")
        #expect(result.maxLanes == 2)

        let mergeRow = result.rows[0]
        #expect(mergeRow.isMerge == true)
        #expect(mergeRow.lane == 0)
        #expect(mergeRow.outgoingSegments.contains(
            GitGraphSegment(fromLane: 0, toLane: 0, colorIndex: 0, kind: .toParent)
        ))
        #expect(mergeRow.outgoingSegments.contains(
            GitGraphSegment(fromLane: 0, toLane: 1, colorIndex: 1, kind: .branchOut)
        ))

        let b1Row = result.rows[1]
        #expect(b1Row.lane == 1)
        #expect(b1Row.colorIndex == 1)
        #expect(b1Row.outgoingSegments.contains(
            GitGraphSegment(fromLane: 0, toLane: 0, colorIndex: 0, kind: .passThrough)
        ))
        #expect(b1Row.outgoingSegments.contains(
            GitGraphSegment(fromLane: 1, toLane: 1, colorIndex: 1, kind: .toParent)
        ))

        let c2Row = result.rows[2]
        #expect(c2Row.lane == 0)
        #expect(c2Row.outgoingSegments.contains(
            GitGraphSegment(fromLane: 0, toLane: 1, colorIndex: 0, kind: .toParent)
        ))

        let c1Row = result.rows[3]
        #expect(c1Row.lane == 1)
        #expect(c1Row.outgoingSegments.isEmpty)
    }

    @Test("Parallel interleaved branches keep distinct lanes without colliding")
    func parallelInterleavedBranches() {
        // Two independent branch tips before sharing base:
        // a2 -> a1 -> base
        // b2 -> b1 -> base
        let commits = [
            makeCommit("a2", parents: ["a1"]),
            makeCommit("b2", parents: ["b1"]),
            makeCommit("a1", parents: ["base"]),
            makeCommit("b1", parents: ["base"]),
            makeCommit("base", parents: []),
        ]

        let result = GitGraphLayoutEngine.layout(commits: commits, headOID: "a2")
        #expect(result.maxLanes == 2)
        #expect(result.rows[0].lane == 0) // a2
        #expect(result.rows[1].lane == 1) // b2
        #expect(result.rows[2].lane == 0) // a1
        #expect(result.rows[3].lane == 1) // b1
        #expect(result.rows[4].lane == 1 || result.rows[4].lane == 0)
        #expect(result.rows[4].outgoingSegments.isEmpty)
    }

    @Test("Octopus merge with 3 parents emits branchOut segments for every secondary parent")
    func octopusMergeThreeParents() {
        let commits = [
            makeCommit("octo", parents: ["p1", "p2", "p3"]),
            makeCommit("p1", parents: ["root"]),
            makeCommit("p2", parents: ["root"]),
            makeCommit("p3", parents: ["root"]),
            makeCommit("root", parents: []),
        ]

        let result = GitGraphLayoutEngine.layout(commits: commits, headOID: "octo")
        #expect(result.maxLanes == 3)
        let octoRow = result.rows[0]
        #expect(octoRow.isMerge == true)
        #expect(octoRow.outgoingSegments.count == 3)
        #expect(octoRow.outgoingSegments.filter { $0.kind == .toParent }.count == 1)
        #expect(octoRow.outgoingSegments.filter { $0.kind == .branchOut }.count == 2)
    }

    @Test("Orphan / multiple roots compact trailing nil slots and wrap 8-color cyclic palette")
    func multipleOrphanRootsAndColorWrap() {
        var commits: [GitCommitNode] = []
        for idx in 0..<10 {
            // Each commit is a separate orphan root so trailing nil compaction keeps lane == 0
            // while color index cycles modulo 8.
            commits.append(makeCommit("orphan-\(idx)", parents: []))
        }

        let result = GitGraphLayoutEngine.layout(commits: commits)
        #expect(result.maxLanes == 1)
        #expect(result.rows.map(\.lane) == Array(repeating: 0, count: 10))
        #expect(result.rows.map(\.colorIndex) == [0, 1, 2, 3, 4, 5, 6, 7, 0, 1])
    }

    @Test("filterRows switches to flat-list mode on search query and respects showTags")
    func filterRowsFlatListAndTags() {
        let tagBadge = GitRefBadge(name: "v1.0.0", fullName: "refs/tags/v1.0.0", kind: .tag)
        let branchBadge = GitRefBadge(name: "main", fullName: "refs/heads/main", kind: .localBranch, isCurrent: true)
        let commits = [
            makeCommit("c2", parents: ["c1"], subject: "Add search", author: "Bob", refs: [branchBadge, tagBadge]),
            makeCommit("c1", parents: [], subject: "Initial commit", author: "Alice"),
        ]
        let base = GitGraphLayoutEngine.layout(commits: commits, headOID: "c2")

        // Hide tags only: graph layout preserved, tag badge stripped
        let withoutTags = GitGraphLayoutEngine.filterRows(base, searchQuery: "", showTags: false)
        #expect(withoutTags.isFlatListMode == false)
        #expect(withoutTags.rows.count == 2)
        #expect(withoutTags.rows[0].commit.refs == [branchBadge])

        // Search active: flat-list mode, segments cleared, matching rows only
        let searched = GitGraphLayoutEngine.filterRows(base, searchQuery: "bob", showTags: true)
        #expect(searched.isFlatListMode == true)
        #expect(searched.maxLanes == 1)
        #expect(searched.rows.count == 1)
        #expect(searched.rows[0].commit.oid == "c2")
        #expect(searched.rows[0].incomingSegments.isEmpty)
        #expect(searched.rows[0].outgoingSegments.isEmpty)
    }

    @Test("Duplicate parentOIDs on a commit are deduplicated before assigning lanes and edges")
    func duplicateParentOIDsDeduplicated() {
        let commits = [
            makeCommit("dup", parents: ["p1", "p1"]),
            makeCommit("p1", parents: []),
        ]

        let result = GitGraphLayoutEngine.layout(commits: commits, headOID: "dup")
        #expect(result.maxLanes == 1)
        #expect(result.rows[0].isMerge == false)
        #expect(result.rows[0].outgoingSegments == [
            GitGraphSegment(fromLane: 0, toLane: 0, colorIndex: 0, kind: .toParent),
        ])
        #expect(result.rows[1].lane == 0)
        #expect(result.rows[1].incomingSegments == [
            GitGraphSegment(fromLane: 0, toLane: 0, colorIndex: 0, kind: .passThrough),
        ])
    }
}
