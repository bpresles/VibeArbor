import Foundation
import Testing
@testable import VibeArborCore

@Suite("M12.2 Worktree-First Branch Naming & Parsing")
struct M12WorktreeCreationTests {
    @Test("WorktreeBranchType prefixes and display names match conventional commit prefixes")
    func branchTypePrefixes() {
        #expect(WorktreeBranchType.allCases.map(\.prefix) == [
            "feat", "fix", "hotfix", "chore", "refactor", "docs", "test", "release",
        ])
        #expect(WorktreeBranchType.feature.displayName == "Feature (feat/)")
        #expect(WorktreeBranchType.hotfix.displayName == "Hotfix (hotfix/)")
    }

    @Test("slugifyForBranch normalizes spaces, uppercase, accents, double dots, .lock, and blank inputs")
    func slugifyForBranch() {
        #expect(WorktreeBranchNaming.slugifyForBranch("New UI Design") == "new-ui-design")
        #expect(WorktreeBranchNaming.slugifyForBranch("Écran d'accueil") == "ecran-d-accueil")
        #expect(WorktreeBranchNaming.slugifyForBranch("feat..test") == "feat-test")
        #expect(WorktreeBranchNaming.slugifyForBranch("branch.lock") == "branch")
        #expect(WorktreeBranchNaming.slugifyForBranch("branch-.lock") == "branch")
        #expect(WorktreeBranchNaming.slugifyForBranch("___") == "")
        #expect(WorktreeBranchNaming.slugifyForBranch("   ") == "")
    }

    @Test("conventionalBranchName combines type prefix and slugified worktree name")
    func conventionalBranchName() {
        #expect(
            WorktreeBranchNaming.conventionalBranchName(type: .feature, worktreeName: "New UI Design")
                == "feat/new-ui-design"
        )
        #expect(
            WorktreeBranchNaming.conventionalBranchName(type: .fix, worktreeName: "   ")
                == ""
        )
    }

    @Test("updatingBranchType handles auto mode, manual known prefix swap, and custom manual branch")
    func updatingBranchType() {
        // Auto mode regenerates from worktreeName
        #expect(
            WorktreeBranchNaming.updatingBranchType(
                in: "feat/old-name",
                to: .hotfix,
                worktreeName: "New UI Design",
                hasManualEdit: false
            ) == "hotfix/new-ui-design"
        )

        // Manual edit with known prefix swaps prefix while keeping custom suffix
        #expect(
            WorktreeBranchNaming.updatingBranchType(
                in: "feat/custom-slug",
                to: .refactor,
                worktreeName: "New UI Design",
                hasManualEdit: true
            ) == "refactor/custom-slug"
        )

        // Manual edit without known prefix preserves custom branch unchanged
        #expect(
            WorktreeBranchNaming.updatingBranchType(
                in: "release-candidate-1",
                to: .fix,
                worktreeName: "New UI Design",
                hasManualEdit: true
            ) == "release-candidate-1"
        )
    }

    @Test("worktreeFolderName preserves case while sanitizing separators, diacritics, and dot sequences")
    func worktreeFolderName() {
        #expect(WorktreeBranchNaming.worktreeFolderName(from: "New UI Design") == "New-UI-Design")
        #expect(WorktreeBranchNaming.worktreeFolderName(from: "new-ui-design") == "new-ui-design")
        #expect(WorktreeBranchNaming.worktreeFolderName(from: "Écran/d'accueil\\test") == "Ecran-d-accueil-test")
        #expect(WorktreeBranchNaming.worktreeFolderName(from: "...") == "")
    }

    @Test("defaultWorktreeName produces folder-safe name from localBranchName")
    func defaultWorktreeName() {
        let option = GitBranchOption(
            name: "origin/feat/new-ui",
            fullRefName: "remotes/origin/feat/new-ui",
            localBranchName: "feat/new-ui",
            remoteName: "origin",
            isRemote: true
        )
        #expect(WorktreeBranchNaming.defaultWorktreeName(forBranch: option) == "feat-new-ui")
    }

    @Test("parseGitBranchAllOutput parses locals and remotes, filters HEAD, tags checked-out, and supports custom remotes")
    func parseGitBranchAllOutput() {
        let stdout = """
        * main
          feat/local-a
        + feat/in-worktree
          remotes/origin/HEAD -> origin/main
          remotes/origin/main
          remotes/origin/feat/remote-b
          remotes/upstream/team/fix/crash
          remotes/my/org/feat/custom-remote
        """

        let parsed = WorktreeBranchNaming.parseGitBranchAllOutput(
            stdout,
            checkedOutBranches: ["main", "feat/in-worktree"],
            knownRemotes: ["origin", "upstream", "my/org"]
        )

        // 3 locals first (current HEAD `main` first, then alphabetical), then 4 remotes alphabetical
        #expect(parsed.count == 7)
        #expect(parsed[0].id == "local:main")
        #expect(parsed[0].isCurrentHead == true)
        #expect(parsed[0].isCheckedOutInWorktree == true)

        #expect(parsed[1].id == "local:feat/in-worktree")
        #expect(parsed[1].isCheckedOutInWorktree == true)

        #expect(parsed[2].id == "local:feat/local-a")
        #expect(parsed[2].isCheckedOutInWorktree == false)

        let remotes = parsed.filter(\.isRemote)
        #expect(remotes.count == 4)
        #expect(!remotes.contains(where: { $0.name.hasSuffix("/HEAD") }))

        let customRemoteBranch = remotes.first(where: { $0.name == "my/org/feat/custom-remote" })
        #expect(customRemoteBranch?.remoteName == "my/org")
        #expect(customRemoteBranch?.localBranchName == "feat/custom-remote")
        #expect(customRemoteBranch?.fullRefName == "remotes/my/org/feat/custom-remote")

        let originMain = remotes.first(where: { $0.name == "origin/main" })
        #expect(originMain?.localBranchName == "main")
        #expect(originMain?.isCheckedOutInWorktree == true)
    }

    @Test("filterBranches matches case-insensitively on name, localBranchName, and remoteName")
    func filterBranches() {
        let options = [
            GitBranchOption(name: "main", fullRefName: "main", localBranchName: "main", isRemote: false, isCurrentHead: true),
            GitBranchOption(
                name: "upstream/feat/login",
                fullRefName: "remotes/upstream/feat/login",
                localBranchName: "feat/login",
                remoteName: "upstream",
                isRemote: true
            ),
        ]

        #expect(WorktreeBranchNaming.filterBranches(options, query: "   ").count == 2)
        #expect(WorktreeBranchNaming.filterBranches(options, query: "LOGIN").map(\.localBranchName) == ["feat/login"])
        #expect(WorktreeBranchNaming.filterBranches(options, query: "UPSTREAM").map(\.remoteName) == ["upstream"])
        #expect(WorktreeBranchNaming.filterBranches(options, query: "nonexistent").isEmpty)
    }
}
