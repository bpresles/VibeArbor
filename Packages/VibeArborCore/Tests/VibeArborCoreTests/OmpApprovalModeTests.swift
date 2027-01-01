import Darwin
import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("OMP Default Launch & Approval Mode")
struct OmpApprovalModeTests {

    private func makeSandbox() throws -> (
        root: URL,
        container: AppGroupContainer,
        worktree: URL,
        dbDir: URL,
        ompRoot: URL,
        outside: URL
    ) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-approval-mode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let container = AppGroupContainer(rootURL: root, isUsingFallback: true)
        let layout = try container.prepareDirectoryLayout()
        let worktree = layout.worktrees.appendingPathComponent("wt-demo", isDirectory: true)
        let srcDir = worktree.appendingPathComponent("src", isDirectory: true)
        let otherDir = worktree.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        try Data("export const a = 1;\n".utf8).write(to: srcDir.appendingPathComponent("a.ts"))
        try Data("export const b = 2;\n".utf8).write(to: srcDir.appendingPathComponent("b.ts"))
        try Data("export const c = 3;\n".utf8).write(to: otherDir.appendingPathComponent("c.ts"))
        try Data("SECRET=1\n".utf8).write(to: worktree.appendingPathComponent(".env"))
        try Data("CERT\n".utf8).write(to: worktree.appendingPathComponent("cert.pem"))
        try Data("KEY\n".utf8).write(to: worktree.appendingPathComponent("id_ed25519"))

        let ompRoot = layout.internalRoot.appendingPathComponent("omp", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("outside\n".utf8).write(to: outside.appendingPathComponent("secret.txt"))

        return (root, container, worktree, layout.db, ompRoot, outside)
    }

    // MARK: - ACPPermissionPolicy across all 4 official modes

    @Test("Yolo auto-approves read, write, exec, redirections, subshells, browser, and subagents while keeping inviolable guards and custom Deny/Ask rules")
    func yoloModeAndInviolableGuards() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let policy = ACPPermissionPolicy(appGroupContainer: sandbox.container)
        policy.setApprovalMode(.yolo)
        #expect(policy.approvalMode() == .yolo)
        #expect(policy.effectiveApprovalMode() == .yolo)

        // Create symlink inside worktree pointing outside
        let symlinkEscape = sandbox.worktree.appendingPathComponent("escape-link.txt")
        try FileManager.default.createSymbolicLink(
            at: symlinkEscape,
            withDestinationURL: sandbox.outside.appendingPathComponent("secret.txt")
        )

        // Yolo auto-approves normal reads, writes, shell, redirections, subshells, git, bun, web, browser, subagents
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .readFile, targetPath: "src/a.ts"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .writeFile, targetPath: "src/a.ts"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .runShell, commandLine: "echo hi > out.txt"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .runShell, commandLine: "echo $(pwd)"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .runShell, commandLine: "rm -rf build"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git push origin main"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .bunCommand, commandLine: "bun run build"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .webFetch, host: "example.com"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .webSearch, host: "api.search.brave.com"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .browserAction, host: "example.com"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .spawnSubAgent, subAgentCount: 6), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)

        // Inviolable confinement & protected DB guards stay .deny even in Yolo
        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: "../../VibeArborInternal.noindex/db/ssh-keys.json"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected protected DB path to be denied in yolo mode")
        }
        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: "/etc/passwd"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected /etc/passwd to be denied in yolo mode")
        }
        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: "escape-link.txt"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected symlink escape to be denied in yolo mode")
        }
        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "cat /etc/passwd > out.txt"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected command-line path escape in redirection to be denied in yolo mode")
        }

        // Denied worktree host remains .deny in Yolo (including via curl in runShell/subshell)
        policy.denyHost("evil.example.com", forWorktree: sandbox.worktree.path)
        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .webFetch, host: "evil.example.com"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected denied host webFetch to remain .deny in yolo mode")
        }
        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "echo $(curl https://evil.example.com/x)"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected curl to denied host in subshell to remain .deny in yolo mode")
        }

        // Inviolable sensitive-file guard remains .requireUserConfirmation in Yolo
        for sensitive in [".env", "cert.pem", "id_ed25519"] {
            if case .requireUserConfirmation = policy.evaluate(
                ACPActionDescriptor(toolKind: .readFile, targetPath: sensitive),
                worktreeRoot: sandbox.worktree.path
            ).decision {} else {
                Issue.record("Expected sensitive file '\(sensitive)' to prompt even in yolo mode")
            }
        }

        // Custom .deny and .ask rules override Yolo
        policy.setCustomRules([
            OmpApprovalRule(scope: .commandPrefix, pattern: "git push --force", action: .deny),
            OmpApprovalRule(scope: .commandPrefix, pattern: "rm -rf", action: .ask),
            OmpApprovalRule(scope: .domain, pattern: "prod.example.com", action: .ask),
        ])
        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git push --force origin main"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected custom Deny rule for git push --force to win in yolo mode")
        }
        if case .requireUserConfirmation = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "rm -rf dist"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected custom Ask rule for rm -rf to win in yolo mode")
        }
        if case .requireUserConfirmation = policy.evaluate(
            ACPActionDescriptor(toolKind: .webFetch, host: "prod.example.com"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected custom Ask domain rule to win in yolo mode")
        }
    }

    @Test("Write mode bug fix: Custom Tool runShell Allow permits non-destructive redirections while guarding escapes and rm -rf")
    func writeModeRedirectionBugFix() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let policy = ACPPermissionPolicy(appGroupContainer: sandbox.container)
        #expect(policy.effectiveApprovalMode() == .write)

        // Without custom rule or session approval, redirection prompts
        if case .requireUserConfirmation = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "echo hi > out.txt"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected redirection without allow rule to require confirmation")
        }

        // Custom Tool: runShell -> Allow permits non-destructive redirection
        policy.setCustomRules([
            OmpApprovalRule(scope: .tool, pattern: "runShell", action: .allow),
        ])
        #expect(
            policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: "echo hi > out.txt"),
                worktreeRoot: sandbox.worktree.path
            ).decision == .autoApprove
        )

        // Escaping path in redirection is still .deny
        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "cat /etc/passwd > out.txt"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected cat /etc/passwd > out.txt to be denied")
        }

        // Destructive rm -rf in redirection still prompts
        let rmEval = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "rm -rf build > out.txt"),
            worktreeRoot: sandbox.worktree.path
        )
        if case .requireUserConfirmation = rmEval.decision {
            #expect(rmEval.isDestructive == true)
        } else {
            Issue.record("Expected rm -rf build > out.txt to require destructive confirmation")
        }
    }

    @Test("Always ask mode auto-approves reads/searches only and prompts for write/edit/exec/localhost browser/subagents unless allowed")
    func alwaysAskMode() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let policy = ACPPermissionPolicy(appGroupContainer: sandbox.container)
        policy.setApprovalMode(.alwaysAsk)

        // Reads/searches auto-approve
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .readFile, targetPath: "src/a.ts"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .searchFiles, targetPath: "src"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)

        // Writes/edits/exec/localhost browser/subagent(1) all prompt
        let prompts: [ACPActionDescriptor] = [
            ACPActionDescriptor(toolKind: .writeFile, targetPath: "src/a.ts"),
            ACPActionDescriptor(toolKind: .editFileHashline, targetPath: "src/a.ts"),
            ACPActionDescriptor(toolKind: .runShell, commandLine: "ls -la"),
            ACPActionDescriptor(toolKind: .runShell, commandLine: "rg hello src"),
            ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git status"),
            ACPActionDescriptor(toolKind: .bunCommand, commandLine: "bun test"),
            ACPActionDescriptor(toolKind: .browserAction, host: "localhost"),
            ACPActionDescriptor(toolKind: .spawnSubAgent, subAgentCount: 1),
        ]
        for action in prompts {
            if case .requireUserConfirmation = policy.evaluate(action, worktreeRoot: sandbox.worktree.path).decision {
            } else {
                Issue.record("Expected always-ask to prompt for \(action)")
            }
        }

        // Custom Allow works
        policy.setCustomRules([
            OmpApprovalRule(scope: .tool, pattern: "writeFile", action: .allow),
            OmpApprovalRule(scope: .commandPrefix, pattern: "git status", action: .allow),
        ])
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .writeFile, targetPath: "src/a.ts"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git status"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)

        // Session approval works
        policy.recordApproval(for: .runShell, response: .approveForWorktree, worktreeRoot: sandbox.worktree.path)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .runShell, commandLine: "ls"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
    }

    @Test("Always ask cached mode caches file + folder per tier (write > read, read does not escalate to write) and resets cleanly")
    func alwaysAskCachedModeAndTiering() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let policy = ACPPermissionPolicy(appGroupContainer: sandbox.container)
        policy.setApprovalMode(.alwaysAskCached)

        // Initially readFile, searchFiles, writeFile all prompt
        for tool in [ACPToolKind.readFile, .searchFiles, .writeFile, .editFileHashline] {
            if case .requireUserConfirmation = policy.evaluate(
                ACPActionDescriptor(toolKind: tool, targetPath: "src/a.ts"),
                worktreeRoot: sandbox.worktree.path
            ).decision {} else {
                Issue.record("Expected \(tool.rawValue) to prompt initially in always-ask-cached")
            }
        }

        // Approve readFile on src/a.ts -> covers readFile/searchFiles on src/a.ts and src/b.ts,
        // NOT src/nested/deep.ts (1-level folder scope), NOT other/c.ts, NOT writeFile
        policy.recordApproval(for: .readFile, response: .approveForWorktree, worktreeRoot: sandbox.worktree.path, targetPath: "src/a.ts")
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .readFile, targetPath: "src/a.ts"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .readFile, targetPath: "src/b.ts"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .searchFiles, targetPath: "src/b.ts"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)

        if case .requireUserConfirmation = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: "src/nested/deep.ts"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected src/nested/deep.ts to still prompt (folder cache must be 1-level)")
        }
        if case .requireUserConfirmation = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: "other/c.ts"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected other/c.ts to still prompt after approving src/a.ts")
        }
        if case .requireUserConfirmation = policy.evaluate(
            ACPActionDescriptor(toolKind: .writeFile, targetPath: "src/a.ts"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected read approval not to escalate to writeFile")
        }

        // Verify root-level README.md isolation on a fresh worktree state:
        // covers sibling package.json at root, NOT src/index.ts
        policy.resetApprovals(forWorktree: sandbox.worktree.path)
        policy.recordApproval(for: .readFile, response: .approveForWorktree, worktreeRoot: sandbox.worktree.path, targetPath: "README.md")
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .readFile, targetPath: "package.json"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        if case .requireUserConfirmation = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: "src/index.ts"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected src/index.ts to prompt when only root README.md was approved")
        }

        // Reset and approve writeFile on src/a.ts -> covers BOTH writeFile/editFileHashline AND readFile/searchFiles on src/a.ts & src/b.ts
        policy.resetApprovals(forWorktree: sandbox.worktree.path)
        if case .requireUserConfirmation = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: "src/a.ts"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected resetApprovals to clear cached file/folder grants")
        }

        policy.recordApproval(for: .writeFile, response: .approveForWorktree, worktreeRoot: sandbox.worktree.path, targetPath: "src/a.ts")
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .writeFile, targetPath: "src/a.ts"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .writeFile, targetPath: "src/b.ts"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .editFileHashline, targetPath: "src/b.ts"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .readFile, targetPath: "src/a.ts"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .readFile, targetPath: "src/b.ts"), worktreeRoot: sandbox.worktree.path).decision == .autoApprove)
    }

    @Test("Session approval mode override takes precedence over configured mode and restores when cleared")
    func sessionApprovalModeOverride() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let policy = ACPPermissionPolicy(appGroupContainer: sandbox.container)
        policy.setApprovalMode(.alwaysAsk)
        #expect(policy.effectiveApprovalMode() == .alwaysAsk)

        if case .requireUserConfirmation = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "ls"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected ls to prompt under alwaysAsk")
        }

        policy.setSessionApprovalModeOverride(.yolo)
        #expect(policy.sessionApprovalModeOverride() == .yolo)
        #expect(policy.effectiveApprovalMode() == .yolo)
        #expect(policy.approvalMode() == .alwaysAsk)
        #expect(
            policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: "ls"),
                worktreeRoot: sandbox.worktree.path
            ).decision == .autoApprove
        )

        policy.setSessionApprovalModeOverride(nil)
        #expect(policy.sessionApprovalModeOverride() == nil)
        #expect(policy.effectiveApprovalMode() == .alwaysAsk)
        if case .requireUserConfirmation = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "ls"),
            worktreeRoot: sandbox.worktree.path
        ).decision {} else {
            Issue.record("Expected ls to prompt again once override is cleared")
        }
    }

    // MARK: - OmpVfsBridge under always-ask-cached

    @Test("OmpVfsBridge reads normal workspace files under always-ask-cached while blocking sensitive files and protected DB")
    func vfsBridgeUnderAlwaysAskCached() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let policy = ACPPermissionPolicy(appGroupContainer: sandbox.container)
        policy.setApprovalMode(.alwaysAskCached)

        let bridge = OmpVfsBridge(
            appGroupContainer: sandbox.container,
            ompConfigRoot: sandbox.ompRoot,
            allowedWorktreeRoots: [sandbox.worktree],
            protectedDBURL: sandbox.dbDir,
            permissionPolicy: policy
        )

        // Normal file read succeeds via sync GET
        let normalEncoded = OmpVfsBridge.base64URLEncode(Data("src/a.ts".utf8))
        let normalRes = bridge.handleSyncGet(op: "read", encodedPath: normalEncoded, worktreeRoot: sandbox.worktree.path)
        #expect(normalRes.status == 200)

        // Sensitive files (.env / .pem) remain blocked (403)
        for sensitive in [".env", "cert.pem"] {
            let encoded = OmpVfsBridge.base64URLEncode(Data(sensitive.utf8))
            let res = bridge.handleSyncGet(op: "read", encodedPath: encoded, worktreeRoot: sandbox.worktree.path)
            #expect(res.status == 403, "Expected 403 for sensitive file \(sensitive)")
        }

        // Protected DB remains blocked (403)
        let dbFile = sandbox.dbDir.appendingPathComponent("secrets.sqlite")
        try Data("db".utf8).write(to: dbFile)
        let dbEncoded = OmpVfsBridge.base64URLEncode(Data(dbFile.path.utf8))
        let dbRes = bridge.handleSyncGet(op: "read", encodedPath: dbEncoded, worktreeRoot: sandbox.worktree.path)
        #expect(dbRes.status == 403)
    }

    // MARK: - OmpConfigurationStore Persistence & JS Config Sync

    @Test("OmpConfigurationStore persists tools.approvalMode, preserves sibling tools keys, defaults missing key to .write, and syncs to JS payload")
    func configurationStoreApprovalMode() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let store = OmpConfigurationStore(ompConfigRoot: sandbox.ompRoot, appGroupContainer: sandbox.container)

        // Missing config.yml defaults to .write
        #expect(try store.loadApprovalMode() == .write)
        #expect(try store.loadSnapshot().approvalMode == .write)
        let defaultPayload = store.buildJSConfigSyncPayload()
        #expect(defaultPayload["approvalMode"] as? String == "write")

        // Seed config.yml with sibling `tools` keys
        try store.ensureAgentDirectory()
        let configURL = store.agentDirectory.appendingPathComponent("config.yml")
        let initialYAML = """
        tools:
          artifactSpillThreshold: 100
          approvalKeys: strict

        theme:
          dark: titanium
        """
        try Data(initialYAML.utf8).write(to: configURL)

        // Save approvalMode and verify sibling tools keys are preserved
        try store.saveApprovalMode(.alwaysAskCached)
        #expect(try store.loadApprovalMode() == .alwaysAskCached)
        #expect(try store.loadSnapshot().approvalMode == .alwaysAskCached)

        let rawYAML = try String(contentsOf: configURL, encoding: .utf8)
        #expect(rawYAML.contains("artifactSpillThreshold: 100"))
        #expect(rawYAML.contains("approvalKeys: strict"))
        #expect(rawYAML.contains("approvalMode: always-ask-cached"))

        let syncPayload = store.buildJSConfigSyncPayload()
        #expect(syncPayload["approvalMode"] as? String == "always-ask-cached")

        try store.saveApprovalMode(.yolo)
        #expect(try store.loadApprovalMode() == .yolo)
        #expect(store.buildJSConfigSyncPayload()["approvalMode"] as? String == "yolo")
    }

    // MARK: - ShellTabCompleter

    @Test("ShellTabCompleter completes omp approval mode flags and values")
    func shellTabCompleterApprovalMode() {
        let cwd = FileManager.default.temporaryDirectory.path

        let flagRes = ShellTabCompleter.complete(line: "omp --", cursorOffset: 6, cwd: cwd)
        #expect(flagRes.candidates == ["--approval-mode", "--help", "--yolo"])

        let aModeRes = ShellTabCompleter.complete(line: "omp --approval-mode a", cursorOffset: 21, cwd: cwd)
        #expect(aModeRes.candidates == ["always-ask", "always-ask-cached"])

        let tuiModeRes = ShellTabCompleter.complete(line: "omp tui --approval-mode y", cursorOffset: 25, cwd: cwd)
        #expect(tuiModeRes.candidates == ["yolo"])
        #expect(tuiModeRes.isUniqueMatch == true)
        #expect(tuiModeRes.insertedText == "yolo ")

        let tuiFlagsRes = ShellTabCompleter.complete(line: "omp tui --", cursorOffset: 10, cwd: cwd)
        #expect(tuiFlagsRes.candidates == ["--approval-mode", "--yolo"])
    }

    @Test("Git inspection subcommands auto-approve in write mode, prompt in alwaysAsk mode, and git clean -f remains destructive")
    func gitInspectionSubcommandsAndCleanDestructivePolicy() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let policy = ACPPermissionPolicy(appGroupContainer: sandbox.container)
        let inspectionCommands = [
            "git rev-list --count HEAD",
            "git merge-base main origin/main",
            "git cat-file -p HEAD:src/a.ts",
            "git ls-files --others --exclude-standard",
            "git ls-tree -r HEAD",
            "git diff-tree -p HEAD~1 HEAD",
        ]

        // .write mode auto-approves read-only git inspection subcommands
        policy.setApprovalMode(.write)
        for cmd in inspectionCommands {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .gitCommand, commandLine: cmd),
                worktreeRoot: sandbox.worktree.path
            )
            #expect(eval.decision == .autoApprove, "Expected .write mode to auto-approve '\(cmd)'")
            #expect(eval.isDestructive == false)
        }

        // git clean -f and git clean --force remain destructive in .write mode
        for cleanCmd in ["git clean -fd", "git clean --force"] {
            let cleanEvalWrite = policy.evaluate(
                ACPActionDescriptor(toolKind: .gitCommand, commandLine: cleanCmd),
                worktreeRoot: sandbox.worktree.path
            )
            if case .requireUserConfirmation = cleanEvalWrite.decision {
                #expect(cleanEvalWrite.isDestructive == true)
            } else {
                Issue.record("Expected \(cleanCmd) to require destructive confirmation in .write mode")
            }
        }

        // .alwaysAsk mode prompts for all git inspection subcommands
        policy.setApprovalMode(.alwaysAsk)
        for cmd in inspectionCommands {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .gitCommand, commandLine: cmd),
                worktreeRoot: sandbox.worktree.path
            )
            if case .requireUserConfirmation = eval.decision {
            } else {
                Issue.record("Expected .alwaysAsk mode to prompt for '\(cmd)'")
            }
        }

        // `less` and `more` are safe shell builtins in .write mode
        policy.setApprovalMode(.write)
        for pagerCmd in ["less README.md", "more README.md"] {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: pagerCmd),
                worktreeRoot: sandbox.worktree.path
            )
            #expect(eval.decision == .autoApprove, "Expected .write mode to auto-approve '\(pagerCmd)'")
            #expect(eval.isDestructive == false)
        }
    }
}
