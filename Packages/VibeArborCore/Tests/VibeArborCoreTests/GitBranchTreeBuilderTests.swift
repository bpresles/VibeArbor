import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("GitBranchTreeBuilder")
struct GitBranchTreeBuilderTests {
    private func makeRef(
        name: String,
        fullName: String,
        kind: GitRefKind,
        isCurrent: Bool = false,
        remoteName: String? = nil,
        oid: String = "abc1234000000000"
    ) -> GitRefItem {
        GitRefItem(
            name: name,
            fullName: fullName,
            kind: kind,
            targetOID: oid,
            shortOID: String(oid.prefix(7)),
            isCurrent: isCurrent,
            remoteName: remoteName
        )
    }

    @Test("buildTree groups Local, Remotes/<remote>, and Tags with slash hierarchy")
    func buildTreeHierarchicalGrouping() {
        let refs: [GitRefItem] = [
            makeRef(name: "HEAD", fullName: "HEAD", kind: .head),
            makeRef(name: "main", fullName: "refs/heads/main", kind: .localBranch, isCurrent: true),
            makeRef(name: "feat/auth/oauth", fullName: "refs/heads/feat/auth/oauth", kind: .localBranch),
            makeRef(name: "origin/main", fullName: "refs/remotes/origin/main", kind: .remoteBranch, remoteName: "origin"),
            makeRef(name: "origin/feat/ui", fullName: "refs/remotes/origin/feat/ui", kind: .remoteBranch, remoteName: "origin"),
            makeRef(name: "v1.0.0", fullName: "refs/tags/v1.0.0", kind: .tag),
            makeRef(name: "release/v2.0", fullName: "refs/tags/release/v2.0", kind: .tag),
        ]

        let tree = GitBranchTreeBuilder.buildTree(from: refs, showTags: true)
        #expect(tree.map(\.displayName) == ["Local", "Remotes", "Tags"])

        let local = tree[0]
        #expect(local.children.map(\.displayName) == ["feat", "main"])
        let feat = local.children[0]
        #expect(feat.isGroup == true)
        #expect(feat.children.map(\.displayName) == ["auth"])
        #expect(feat.children[0].children.map(\.displayName) == ["oauth"])
        #expect(feat.children[0].children[0].kind == .branch)

        let remotes = tree[1]
        #expect(remotes.children.map(\.displayName) == ["origin"])
        let origin = remotes.children[0]
        #expect(origin.children.map(\.displayName) == ["feat", "main"])

        let tags = tree[2]
        #expect(tags.children.map(\.displayName) == ["release", "v1.0.0"])
        #expect(tags.children[0].children[0].kind == .tag)

        let treeNoTags = GitBranchTreeBuilder.buildTree(from: refs, showTags: false)
        #expect(treeNoTags.map(\.displayName) == ["Local", "Remotes"])
    }

    @Test("flatten respects expandedIDs and preserves matching ancestors on searchQuery")
    func flattenExpansionAndSearch() {
        let refs: [GitRefItem] = [
            makeRef(name: "main", fullName: "refs/heads/main", kind: .localBranch, isCurrent: true),
            makeRef(name: "feat/graph-ui", fullName: "refs/heads/feat/graph-ui", kind: .localBranch),
            makeRef(name: "origin/main", fullName: "refs/remotes/origin/main", kind: .remoteBranch, remoteName: "origin"),
        ]

        let tree = GitBranchTreeBuilder.buildTree(from: refs, showTags: true)

        // Collapsed by default when expandedIDs is empty
        let collapsedRows = GitBranchTreeBuilder.flatten(nodes: tree, expandedIDs: [])
        #expect(collapsedRows.map(\.node.displayName) == ["Local", "Remotes"])
        #expect(collapsedRows.allSatisfy { $0.depth == 0 && !$0.isExpanded })

        // Expand Local only
        let localOnly = GitBranchTreeBuilder.flatten(
            nodes: tree,
            expandedIDs: [GitBranchTreeBuilder.localGroupID]
        )
        #expect(localOnly.map(\.node.displayName) == ["Local", "feat", "main", "Remotes"])
        #expect(localOnly[1].depth == 1)

        // Search force-expands matching ancestor groups even when expandedIDs is empty
        let searchRows = GitBranchTreeBuilder.flatten(
            nodes: tree,
            expandedIDs: [],
            searchQuery: "graph-ui"
        )
        #expect(searchRows.map(\.node.displayName) == ["Local", "feat", "graph-ui"])
        #expect(searchRows.map(\.depth) == [0, 1, 2])
        #expect(searchRows[0].isExpanded == true)
        #expect(searchRows[1].isExpanded == true)
    }
}
