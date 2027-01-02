import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore M2 Agent & LLM")
struct VibeArborCoreM2AgentTests {

    // MARK: - ACPPermissionPolicy

    @Test("ACPPermissionPolicy auto-approves safe worktree tools and gates sensitive or destructive actions")
    func acpPermissionPolicyRules() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-acp-policy-\(UUID().uuidString)", isDirectory: true)
        let dbDir = tempRoot.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        let worktreeDir = tempRoot.appendingPathComponent("VibeArborInternal.noindex/worktrees/app", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let policy = ACPPermissionPolicy(protectedDBURL: dbDir)

        // Auto-approved local tools inside worktree
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .readFile, targetPath: "src/index.ts"), worktreeRoot: worktreeDir.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .editFileHashline, targetPath: "src/index.ts"), worktreeRoot: worktreeDir.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .bunCommand, commandLine: "bun test"), worktreeRoot: worktreeDir.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .runShell, commandLine: "rg hello src"), worktreeRoot: worktreeDir.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git status"), worktreeRoot: worktreeDir.path).decision == .autoApprove)
        #expect(policy.evaluate(ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git commit -m feat"), worktreeRoot: worktreeDir.path).decision == .autoApprove)

        // Sensitive files require confirmation
        for sensitive in [".env", ".env.production", "certs/server.pem", "id_ed25519"] {
            let eval = policy.evaluate(ACPActionDescriptor(toolKind: .readFile, targetPath: sensitive), worktreeRoot: worktreeDir.path)
            if case .requireUserConfirmation = eval.decision {
                // expected
            } else {
                Issue.record("Expected confirmation for sensitive file \(sensitive), got \(eval.decision)")
            }
        }

        // git push --force requires confirmation & isDestructive == true
        let forcePush = policy.evaluate(
            ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git push --force origin main"),
            worktreeRoot: worktreeDir.path
        )
        #expect(forcePush.isDestructive == true)
        if case .requireUserConfirmation = forcePush.decision {
            // expected
        } else {
            Issue.record("Expected confirmation for git push --force")
        }

        // Path traversal into db/ is denied
        let dbEscape = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: "../../db/ssh-keys.json"),
            worktreeRoot: worktreeDir.path
        )
        if case .deny = dbEscape.decision {
            // expected
        } else {
            Issue.record("Expected deny for ../../db/ssh-keys.json, got \(dbEscape.decision)")
        }

        // Symlink escape outside worktree is denied
        let secretOutside = outsideDir.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: secretOutside)
        let symlinkInside = worktreeDir.appendingPathComponent("escape-link.txt")
        try FileManager.default.createSymbolicLink(at: symlinkInside, withDestinationURL: secretOutside)

        let symlinkEval = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: "escape-link.txt"),
            worktreeRoot: worktreeDir.path
        )
        if case .deny = symlinkEval.decision {
            // expected
        } else {
            Issue.record("Expected symlink escape to be denied, got \(symlinkEval.decision)")
        }

        // Broken symlink and non-existent leaf under symlinked dir are also denied
        let brokenSymlink = worktreeDir.appendingPathComponent("broken-outside")
        try FileManager.default.createSymbolicLink(
            at: brokenSymlink,
            withDestinationURL: outsideDir.appendingPathComponent("does-not-exist-yet")
        )
        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .writeFile, targetPath: "broken-outside/newfile.ts"),
            worktreeRoot: worktreeDir.path
        ).decision {
            // expected
        } else {
            Issue.record("Expected broken symlink pointing outside worktree to be denied")
        }

        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: "missing_dir/../../db/ssh-keys.json"),
            worktreeRoot: worktreeDir.path
        ).decision {
            // expected
        } else {
            Issue.record("Expected non-existent suffix traversal into db/ to be denied")
        }

        // Compound shell injection & absolute path escapes
        let compoundPush = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "ls && git push --force origin main"),
            worktreeRoot: worktreeDir.path
        )
        #expect(compoundPush.isDestructive == true)
        if case .requireUserConfirmation = compoundPush.decision {
            // expected
        } else {
            Issue.record("Expected compound shell `ls && git push --force` to require confirmation")
        }

        let absRead = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "cat /etc/passwd"),
            worktreeRoot: worktreeDir.path
        )
        if case .deny = absRead.decision {
            // expected
        } else {
            Issue.record("Expected `cat /etc/passwd` to be denied, got \(absRead.decision)")
        }

        for forceCmd in ["git push -uf origin main", "git push origin +main"] {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .gitCommand, commandLine: forceCmd),
                worktreeRoot: worktreeDir.path
            )
            #expect(eval.isDestructive == true)
            if case .requireUserConfirmation = eval.decision {
                // expected
            } else {
                Issue.record("Expected destructive confirmation for `\(forceCmd)`")
            }
        }

        // Per-worktree allowlist caches approveForWorktree for webFetch
        let fetchAction = ACPActionDescriptor(toolKind: .webFetch, host: "bun.sh")
        if case .requireUserConfirmation = policy.evaluate(fetchAction, worktreeRoot: worktreeDir.path).decision {
            // expected initially
        } else {
            Issue.record("Expected webFetch confirmation before approval")
        }
        policy.recordApproval(for: .webFetch, response: .approveForWorktree, worktreeRoot: worktreeDir.path)
        #expect(policy.evaluate(fetchAction, worktreeRoot: worktreeDir.path).decision == .autoApprove)
    }

    @Test("ACPPermissionPolicy gates varbor workspaces delete/remove as destructive except in yolo or --help")
    func acpPermissionPolicyWorkspacesDeleteConfirmation() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-acp-wsdel-\(UUID().uuidString)", isDirectory: true)
        let worktreeDir = tempRoot.appendingPathComponent("worktrees/app", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let policy = ACPPermissionPolicy(protectedDBURL: tempRoot.appendingPathComponent("db"))

        for mode in [OmpApprovalMode.write, OmpApprovalMode.alwaysAsk, OmpApprovalMode.alwaysAskCached] {
            policy.setApprovalMode(mode)
            for cmd in [
                "varbor workspaces delete test-ws",
                "varbor workspaces remove test-ws",
                "paradev workspaces delete test-ws",
                "superset workspaces delete test-ws",
                "./varbor workspaces delete test-ws",
                "varbor workspaces delete ws -- --help",
                "varbor workspaces delete -- --help",
            ] {
                let eval = policy.evaluate(
                    ACPActionDescriptor(toolKind: .runShell, commandLine: cmd),
                    worktreeRoot: worktreeDir.path
                )
                #expect(eval.isDestructive == true)
                if case .requireUserConfirmation = eval.decision {
                    // expected
                } else {
                    Issue.record("Expected destructive confirmation for `\(cmd)` in mode \(mode.rawValue), got \(eval.decision)")
                }
            }

            let absPathEval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: "/usr/local/bin/varbor workspaces delete test-ws"),
                worktreeRoot: worktreeDir.path
            )
            if case .deny = absPathEval.decision {
                // Absolute path outside worktree is blocked by path-escape guard
            } else {
                Issue.record("Expected .deny for absolute path /usr/local/bin/varbor in mode \(mode.rawValue), got \(absPathEval.decision)")
            }
        }

        // --help does NOT require destructive confirmation
        policy.setApprovalMode(.write)
        let helpEval = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "varbor workspaces delete --help"),
            worktreeRoot: worktreeDir.path
        )
        #expect(helpEval.isDestructive == false)
        #expect(helpEval.decision == .autoApprove)

        // .yolo auto-approves
        policy.setApprovalMode(.yolo)
        let yoloEval = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "varbor workspaces delete test-ws"),
            worktreeRoot: worktreeDir.path
        )
        #expect(yoloEval.isDestructive == false)
        #expect(yoloEval.decision == .autoApprove)
    }

    @Test("ShellCommandScanner & ACPPermissionPolicy eliminate quoted slash/redirection false positives while preserving strict security guards")
    func shellCommandScannerAndPolicyGuards() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-acp-scanner-\(UUID().uuidString)", isDirectory: true)
        let dbDir = tempRoot.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        let worktreeDir = tempRoot.appendingPathComponent("VibeArborInternal.noindex/worktrees/app", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let policy = ACPPermissionPolicy(protectedDBURL: dbDir)

        // 1. False positives resolved: read-only builtins auto-approve immediately in `.write` mode
        let autoApprovedCommands = [
            "grep '/a/b' f.txt",
            "rg '/api/v1' src",
            #"jq '.a = "/foo"' f.json"#,
            "jq 'select(.x > 2)' f.json",
            "echo '/api/v1'",
            "echo '$(literal)'",
        ]
        for cmd in autoApprovedCommands {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: cmd),
                worktreeRoot: worktreeDir.path
            )
            #expect(eval.decision == .autoApprove, "Expected autoApprove for `\(cmd)`, got \(eval.decision)")
        }

        // Non-builtin text/stream commands (`sed`, `awk`, `cut`, `tr`) are NOT denied as path escapes,
        // do not trigger false redirection prompts (e.g. `awk '$1 > 5'`), and auto-approve once `.runShell` is approved.
        let nonBuiltinCommands = [
            "sed '/beta/p' f.txt",
            "sed -i 's|/a|/b|g' f.txt",
            "awk '/x/{print $1}' f.txt",
            #"awk 'BEGIN{FS="/"}' f.txt"#,
            "awk -F / '{print}' f.txt",
            "awk '$1 > 5' f.txt",
            "cut -d / -f2 f.txt",
            "tr '/' '-'",
        ]
        for cmd in nonBuiltinCommands {
            let initialEval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: cmd),
                worktreeRoot: worktreeDir.path
            )
            if case let .requireUserConfirmation(reason) = initialEval.decision {
                #expect(!reason.contains("redirections"), "Unexpected redirection prompt for `\(cmd)`: \(reason)")
            } else {
                Issue.record("Expected non-deny confirmation before .runShell approval for `\(cmd)`, got \(initialEval.decision)")
            }
        }

        // Approve `.runShell` for the worktree -> all non-builtin false-positive cases now auto-approve
        policy.recordApproval(for: .runShell, response: .approveForWorktree, worktreeRoot: worktreeDir.path)
        for cmd in nonBuiltinCommands {
            let approvedEval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: cmd),
                worktreeRoot: worktreeDir.path
            )
            #expect(approvedEval.decision == .autoApprove, "Expected autoApprove after .runShell approval for `\(cmd)`, got \(approvedEval.decision)")
        }

        // 2. Destructive `find ... -delete` stays `isDestructive == true` and requires confirmation even after `.runShell` approval
        let findDeleteEval = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "find . -name '*.tmp' -delete"),
            worktreeRoot: worktreeDir.path
        )
        #expect(findDeleteEval.isDestructive == true)
        if case .requireUserConfirmation = findDeleteEval.decision {
            // expected
        } else {
            Issue.record("Expected `find ... -delete` to require confirmation even after .runShell approval")
        }

        // 3. Security MUST STILL BE `.deny` (even after `.runShell` worktree approval)
        let deniedCommands = [
            "cat '/etc/passwd'",
            "rm -rf '/'",
            "sed -i '/beta/p' /etc/passwd",
            "sed -f /etc/passwd f.txt",
            "awk -f /etc/passwd f.txt",
            "awk '/x/{print}' /etc/passwd",
            "grep '/beta' /etc/passwd",
            "grep -f /etc/passwd pat f",
            "curl -o/etc/passwd https://docs.rs",
            "curl -o /etc/passwd https://docs.rs",
            "curl --output=/etc/passwd https://docs.rs",
            "timeout 5 cat /etc/passwd",
            "xargs -0 -n 1 sed -i 's/a/b/' /etc/passwd",
            "echo hi > /etc/passwd",
            "echo hi > '/etc/passwd'",
            "echo $(cat /etc/passwd)",
            "FOO=/etc/passwd cat f.txt",
            "echo VibeArborInternal.noindex/db/x",
            "cat $'/etc/passwd'",
            #"cat $'\x2fetc\x2fpasswd'"#,
            "cat '/etc/passwd",
            "echo 'foo && cat /etc/passwd",
        ]
        for cmd in deniedCommands {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: cmd),
                worktreeRoot: worktreeDir.path
            )
            if case .deny = eval.decision {
                // expected
            } else {
                Issue.record("Expected .deny for `\(cmd)`, got \(eval.decision)")
            }
        }

        // Unclosed quote without path escape still fails closed (parseFailed == true, never auto-approves)
        let unclosedNoPathSegments = ShellCommandScanner.scanCommandLine("echo 'unclosed")
        #expect(unclosedNoPathSegments.first?.parseFailed == true)
        let unclosedEval = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "echo 'unclosed"),
            worktreeRoot: worktreeDir.path
        )
        if case .requireUserConfirmation = unclosedEval.decision {
            // expected
        } else {
            Issue.record("Expected unclosed quote to require confirmation, got \(unclosedEval.decision)")
        }

        // Nested substitution exceeding maxRecursionDepth = 8 sets parseFailed = true
        let deepSubst = "echo " + String(repeating: "$(", count: 9) + "id" + String(repeating: ")", count: 9)
        let deepSegments = ShellCommandScanner.scanCommandLine(deepSubst)
        #expect(deepSegments.first?.parseFailed == true)

        // fdDuplication tokens (`2>&1`, `1>&2`, `>&2`, `1>&1`, `2>&2`) are not treated as path operands
        let fdDupSegments = ShellCommandScanner.scanCommandLine("echo ok 2>&1 1>&2 >&2 1>&1 2>&2")
        #expect(fdDupSegments.count == 1)
        let fdDupKinds = fdDupSegments[0].tokens.filter { $0.kind == .fdDuplication }
        #expect(fdDupKinds.count == 5)
        let fdCandidates = ShellCommandScanner.extractPathCandidates(in: fdDupSegments[0])
        #expect(fdCandidates.pathOperands.isEmpty)
    }

    @Test("ACPPermissionPolicy enforces timeout -- duration consumption, wrapped domain rules, and URL-scheme path guard")
    func timeoutEndOfFlagsWrappedDomainsAndSchemePathGuard() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-acp-review-\(UUID().uuidString)", isDirectory: true)
        let dbDir = tempRoot.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        let worktreeDir = tempRoot.appendingPathComponent("VibeArborInternal.noindex/worktrees/app", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let policy = ACPPermissionPolicy(protectedDBURL: dbDir)
        policy.recordApproval(for: .runShell, response: .approveForWorktree, worktreeRoot: worktreeDir.path)

        // Major #2: `timeout -- <duration> <cmd>` consumes duration before evaluating wrapped command
        let findDelete = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "timeout -- -5 find . -delete"),
            worktreeRoot: worktreeDir.path
        )
        #expect(findDelete.isDestructive == true)
        if case .requireUserConfirmation = findDelete.decision {
            // expected
        } else {
            Issue.record("Expected confirmation for `timeout -- -5 find . -delete`, got \(findDelete.decision)")
        }

        let rmRf = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "timeout -- 5 rm -rf src"),
            worktreeRoot: worktreeDir.path
        )
        #expect(rmRf.isDestructive == true)
        if case .requireUserConfirmation = rmRf.decision {
            // expected
        } else {
            Issue.record("Expected confirmation for `timeout -- 5 rm -rf src`, got \(rmRf.decision)")
        }

        let curlUnapproved = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "timeout -- 5 curl https://unapproved.example"),
            worktreeRoot: worktreeDir.path
        )
        if case let .requireUserConfirmation(reason) = curlUnapproved.decision {
            #expect(reason.contains("unapproved.example"))
        } else {
            Issue.record("Expected .webFetch host confirmation for `timeout -- 5 curl https://unapproved.example`, got \(curlUnapproved.decision)")
        }

        policy.approveHost("approved.example", forWorktree: worktreeDir.path)
        let curlApproved = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "timeout -- 5 curl https://approved.example"),
            worktreeRoot: worktreeDir.path
        )
        #expect(curlApproved.decision == .autoApprove)

        // Minor #6a: custom .domain rules match wrapped & command-substitution curl invocations
        policy.setCustomRules([
            OmpApprovalRule(scope: .domain, pattern: "blocked.example", action: .deny),
            OmpApprovalRule(scope: .domain, pattern: "ask.example", action: .ask),
        ])
        for blockedCmd in [
            "timeout 5 curl https://blocked.example/path",
            "FOO=1 curl https://blocked.example/path",
            "echo $(curl https://blocked.example/path)",
        ] {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: blockedCmd),
                worktreeRoot: worktreeDir.path
            )
            if case .deny = eval.decision {
                // expected
            } else {
                Issue.record("Expected custom .domain deny for `\(blockedCmd)`, got \(eval.decision)")
            }
        }
        for askCmd in [
            "timeout 5 curl https://ask.example/path",
            "FOO=1 curl https://ask.example/path",
            "echo $(curl https://ask.example/path)",
        ] {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: askCmd),
                worktreeRoot: worktreeDir.path
            )
            if case .requireUserConfirmation = eval.decision {
                // expected
            } else {
                Issue.record("Expected custom .domain ask for `\(askCmd)`, got \(eval.decision)")
            }
        }

        // Minor #6b: `://` skip is restricted to URL-capable commands/operands
        let deniedSchemeBypassCommands = [
            "cat https://foo/../../../etc/passwd",
            "cat https://foo/VibeArborInternal.noindex/db",
            "head https://foo/../../../etc/passwd",
            "tail https://foo/../../../etc/passwd",
            "sed 's/a/b/' https://foo/../../../etc/passwd",
            "awk '{print}' https://foo/../../../etc/passwd",
            "rm -rf https://foo/../../../etc/passwd",
            "cp https://foo/../../../etc/passwd .",
            "mv https://foo/../../../etc/passwd .",
            "curl -o https://foo/../../../etc/passwd https://approved.example",
            "curl file:///etc/VibeArborInternal.noindex/db",
        ]
        for cmd in deniedSchemeBypassCommands {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: cmd),
                worktreeRoot: worktreeDir.path
            )
            if case .deny = eval.decision {
                // expected
            } else {
                Issue.record("Expected .deny for `\(cmd)`, got \(eval.decision)")
            }
        }

        // Legitimate URL operands in URL-capable commands remain permitted (not falsely denied as path escapes)
        let allowedURLCommands = [
            "curl https://approved.example/crates/serde",
            "git clone https://github.com/org/repo.git",
        ]
        for cmd in allowedURLCommands {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: cmd),
                worktreeRoot: worktreeDir.path
            )
            if case .deny = eval.decision {
                Issue.record("Did not expect .deny for `\(cmd)`, got \(eval.decision)")
            }
        }
    }

    // MARK: - LLMProviderStore

    @Test("LLMProviderStore enforces HTTPS for cloud & Tailscale and permits local LAN HTTP only with opt-in")
    func llmProviderStoreEndpointValidationAndPersistence() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-llm-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let keychain = InMemoryKeychainStore()
        let metadataFile = tempRoot.appendingPathComponent("llm-providers.json")
        let store = LLMProviderStore(keychain: keychain, metadataFileURL: metadataFile)

        // Cloud HTTP rejected
        let badCloud = LLMProviderConfig(
            kind: .openAI,
            displayName: "OpenAI Insecure",
            baseURL: "http://api.openai.com/v1",
            defaultModel: "gpt-5",
            isLANEndpoint: false,
            keychainTag: "llm.bad"
        )
        #expect(throws: LLMProviderStore.StoreError.self) {
            _ = try store.saveProvider(badCloud, apiKey: "sk-123")
        }

        // Public HTTP rejected even when LAN flags set
        let badPublicLAN = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Public HTTP",
            baseURL: "http://example.com:11434/v1",
            defaultModel: "llama3",
            isLANEndpoint: true,
            keychainTag: "llm.pub",
            allowPlaintextLAN: true
        )
        #expect(throws: LLMProviderStore.StoreError.self) {
            _ = try store.saveProvider(badPublicLAN, apiKey: nil)
        }

        // Plaintext HTTP to Tailscale CGNAT (100.64.0.0/10) is blocked by iOS ATS and must guide to tailscale serve / .ts.net
        let badTailscaleHTTP = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Mac Studio Tailscale HTTP",
            baseURL: "http://100.64.0.5:11434/v1",
            defaultModel: "qwen2.5-coder:32b",
            isLANEndpoint: true,
            keychainTag: "llm.tailscale.http",
            allowPlaintextLAN: true
        )
        #expect {
            _ = try store.saveProvider(badTailscaleHTTP, apiKey: nil)
        } throws: { error in
            guard case let .insecureEndpoint(message) = error as? LLMProviderStore.StoreError else {
                return false
            }
            return message.contains("tailscale serve") && message.contains("ts.net")
        }

        // Tailscale HTTPS (*.ts.net) is allowed without plaintext LAN opt-in
        let tailscaleHTTPS = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Mac Studio Tailscale HTTPS",
            baseURL: "https://mac-studio.tailnet.ts.net/v1",
            defaultModel: "qwen2.5-coder:32b",
            isLANEndpoint: true,
            keychainTag: "llm.tailscale",
            allowPlaintextLAN: false
        )
        let saved = try store.saveProvider(tailscaleHTTPS, apiKey: "lan-secret-xyz")
        #expect(saved.baseURL == "https://mac-studio.tailnet.ts.net/v1")
        #expect(try store.loadAPIKey(for: saved) == "lan-secret-xyz")

        // RFC 1918 and .local HTTP remain allowed when isLANEndpoint && allowPlaintextLAN
        let lan192 = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Local 192.168",
            baseURL: "http://192.168.1.10:11434/v1",
            defaultModel: "qwen2.5-coder:7b",
            isLANEndpoint: true,
            keychainTag: "llm.lan192",
            allowPlaintextLAN: true
        )
        let saved192 = try store.saveProvider(lan192, apiKey: nil)
        #expect(saved192.baseURL == "http://192.168.1.10:11434/v1")

        let lanBonjour = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Local Bonjour",
            baseURL: "http://mac-studio.local:11434/v1",
            defaultModel: "qwen2.5-coder:7b",
            isLANEndpoint: true,
            keychainTag: "llm.bonjour",
            allowPlaintextLAN: true
        )
        let savedBonjour = try store.saveProvider(lanBonjour, apiKey: nil)
        #expect(savedBonjour.baseURL == "http://mac-studio.local:11434/v1")

        // Domain-prefix spoofing of private/CGNAT IPs must be rejected
        for spoofed in [
            "http://10.0.0.1.attacker.com/v1",
            "http://100.64.0.1.evil.org/v1",
            "http://10.0.0.+1/v1",
        ] {
            let spoofConfig = LLMProviderConfig(
                kind: .customOpenAILAN,
                displayName: "Spoof",
                baseURL: spoofed,
                defaultModel: "llama3",
                isLANEndpoint: true,
                keychainTag: "llm.spoof",
                allowPlaintextLAN: true
            )
            #expect(throws: LLMProviderStore.StoreError.self) {
                _ = try store.saveProvider(spoofConfig, apiKey: nil)
            }
        }

        // Verify API key is not written to disk JSON
        let jsonOnDisk = try String(contentsOf: metadataFile, encoding: .utf8)
        #expect(!jsonOnDisk.contains("lan-secret-xyz"))
    }

    // MARK: - UnifiedLLMClient SSE

    @Test("UnifiedLLMClient streams Anthropic, OpenAI/LAN Ollama, and Google Gemini SSE payloads")
    func unifiedLLMClientStreamsAllThreeFormats() async throws {
        // 1. Anthropic
        let anthropicSSE = """
        event: content_block_delta
        data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Hello "}}

        event: content_block_start
        data: {"type":"content_block_start","content_block":{"type":"tool_use","id":"toolu_1","name":"read_file","input":{}}}

        event: content_block_delta
        data: {"type":"content_block_delta","delta":{"type":"input_json_delta","partial_json":"{\\"path\\":\\"index.ts\\"}"}}

        event: content_block_stop
        data: {"type":"content_block_stop"}

        event: message_stop
        data: {"type":"message_stop"}
        """

        // 2. OpenAI / LAN Ollama (keyless)
        let openAISSE = """
        data: {"choices":[{"delta":{"content":"LAN OK"}}]}

        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"bun_command","arguments":"{\\"command\\":\\"bun test\\"}"}}]}}]}

        data: [DONE]
        """

        // 3. Google Gemini
        let geminiSSE = """
        data: {"candidates":[{"content":{"parts":[{"text":"Gemini "}]},"finishReason":null}]}

        data: {"candidates":[{"content":{"parts":[{"functionCall":{"name":"git_command","args":{"command":"git status"}}}]},"finishReason":"STOP"}]}
        """

        let transport = M2MockHTTPTransport(handlers: [
            { req in
                #expect(req.value(forHTTPHeaderField: "x-api-key") == "sk-ant-1")
                #expect(req.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
                #expect(req.url?.path.hasSuffix("/v1/messages") == true)
                return (Data(anthropicSSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            { req in
                #expect(req.value(forHTTPHeaderField: "Authorization") == nil) // keyless Ollama
                #expect(req.url?.path.hasSuffix("/v1/chat/completions") == true)
                return (Data(openAISSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            { req in
                #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == "goog-key-1")
                #expect(req.url?.query?.contains("alt=sse") == true)
                return (Data(geminiSSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
        ])

        let client = UnifiedLLMClient(transport: transport)

        let anthropic = LLMProviderConfig(
            kind: .anthropic,
            displayName: "Anthropic",
            baseURL: "https://api.anthropic.com/v1",
            defaultModel: "claude-sonnet-4-5",
            isLANEndpoint: false,
            keychainTag: "ant"
        )
        var antEvents: [LLMStreamEvent] = []
        for try await event in client.streamChat(
            provider: anthropic,
            apiKey: "sk-ant-1",
            messages: [LLMChatMessageInput(role: "user", content: "hi")]
        ) {
            antEvents.append(event)
        }
        #expect(antEvents.contains(.textDelta("Hello ")))
        #expect(antEvents.contains(.toolCall(LLMToolCall(id: "toolu_1", name: "read_file", argumentsJSON: "{\"path\":\"index.ts\"}"))))

        let ollama = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Ollama",
            baseURL: "http://192.168.1.10:11434/v1",
            defaultModel: "qwen2.5-coder:32b",
            isLANEndpoint: true,
            keychainTag: "ollama",
            allowPlaintextLAN: true
        )
        var oaiEvents: [LLMStreamEvent] = []
        for try await event in client.streamChat(
            provider: ollama,
            apiKey: nil,
            messages: [LLMChatMessageInput(role: "user", content: "hi")]
        ) {
            oaiEvents.append(event)
        }
        #expect(oaiEvents.contains(.textDelta("LAN OK")))
        #expect(oaiEvents.contains(.toolCall(LLMToolCall(id: "call_1", name: "bun_command", argumentsJSON: "{\"command\":\"bun test\"}"))))

        let gemini = LLMProviderConfig(
            kind: .googleGemini,
            displayName: "Gemini",
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            defaultModel: "gemini-2.5-pro",
            isLANEndpoint: false,
            keychainTag: "gem"
        )
        var gemEvents: [LLMStreamEvent] = []
        for try await event in client.streamChat(
            provider: gemini,
            apiKey: "goog-key-1",
            messages: [LLMChatMessageInput(role: "user", content: "hi")]
        ) {
            gemEvents.append(event)
        }
        #expect(gemEvents.contains(.textDelta("Gemini ")))
        #expect(gemEvents.contains(where: {
            if case let .toolCall(tc) = $0 { return tc.name == "git_command" }
            return false
        }))
    }

    @Test("UnifiedLLMClient redacts API keys on HTTP errors, emits single Anthropic completed, and sends Gemini functionCall history")
    func unifiedLLMClientRedactionAndMultiTurnGemini() async throws {
        // Verify Anthropic emits exactly 1 .completed when both message_delta and message_stop are present
        let antDualStopSSE = """
        event: content_block_delta
        data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Hi"}}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}

        event: message_stop
        data: {"type":"message_stop"}
        """

        let transport = M2MockHTTPTransport(handlers: [
            { req in
                (Data(antDualStopSSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            { req in
                let errJSON = #"{"error":{"message":"Invalid key Bearer sk-ant-secret-999 and goog-secret"}}"#
                return (Data(errJSON.utf8), HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
            },
            { req in
                let body = try #require(req.httpBody)
                let bodyStr = String(data: body, encoding: .utf8) ?? ""
                #expect(bodyStr.contains("\"functionCall\""))
                #expect(bodyStr.contains("\"functionResponse\""))
                let okSSE = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"All set\"}]},\"finishReason\":\"STOP\"}]}\n"
                return (Data(okSSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
        ])

        let client = UnifiedLLMClient(transport: transport)
        let antProvider = LLMProviderConfig(
            kind: .anthropic,
            displayName: "Anthropic",
            baseURL: "https://api.anthropic.com/v1",
            defaultModel: "claude-sonnet-4-5",
            isLANEndpoint: false,
            keychainTag: "ant"
        )
        var antEvents: [LLMStreamEvent] = []
        for try await ev in client.streamChat(
            provider: antProvider,
            apiKey: "sk-ant-1",
            messages: [LLMChatMessageInput(role: "user", content: "hi")]
        ) {
            antEvents.append(ev)
        }
        let completedCount = antEvents.filter {
            if case .completed = $0 { return true }
            return false
        }.count
        #expect(completedCount == 1)
        #expect(antEvents.contains(.completed(stopReason: "end_turn")))

        // Error body redaction
        do {
            for try await _ in client.streamChat(
                provider: antProvider,
                apiKey: "goog-secret",
                messages: [LLMChatMessageInput(role: "user", content: "hi")]
            ) {}
            Issue.record("Expected HTTP 401 ForgeError")
        } catch let error as ForgeError {
            if case let .httpError(statusCode, msg) = error {
                #expect(statusCode == 401)
                #expect(!msg.contains("sk-ant-secret-999"))
                #expect(!msg.contains("goog-secret"))
            } else {
                Issue.record("Unexpected ForgeError: \(error)")
            }
        }

        // Multi-turn Gemini emits functionCall in model role
        let gemProvider = LLMProviderConfig(
            kind: .googleGemini,
            displayName: "Gemini",
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            defaultModel: "gemini-2.5-pro",
            isLANEndpoint: false,
            keychainTag: "gem"
        )
        var gemEvents: [LLMStreamEvent] = []
        for try await ev in client.streamChat(
            provider: gemProvider,
            apiKey: "goog-key",
            messages: [
                LLMChatMessageInput(role: "user", content: "check status"),
                LLMChatMessageInput(
                    role: "assistant",
                    content: "",
                    toolCalls: [LLMToolCall(id: "tc1", name: "git_command", argumentsJSON: "{\"command\":\"git status\"}")]
                ),
                LLMChatMessageInput(role: "tool", content: "clean", toolCallID: "tc1", toolName: "git_command"),
            ]
        ) {
            gemEvents.append(ev)
        }
        #expect(gemEvents.contains(.textDelta("All set")))
    }

    // MARK: - ACPOrchestrator

    @Test("ACPOrchestrator handles permission pause/resume, mid-turn steering, and cancellation")
    @MainActor
    func acpOrchestratorTurnPermissionAndSteer() async throws {
        let tempWorktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-orch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWorktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempWorktree) }

        // Round 1: model requests git push (triggers .waitingPermission)
        let round1SSE = """
        data: {"choices":[{"delta":{"content":"Pushing changes..."}}]}

        data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"tc_push","function":{"name":"git_command","arguments":"{\\"command\\":\\"git push origin main\\"}"}}]}}]}

        data: [DONE]
        """
        // Round 2 (after tool completes): final assistant summary
        let round2SSE = """
        data: {"choices":[{"delta":{"content":"Done pushing."}}]}

        data: [DONE]
        """
        // Round 3 (drained from steer queue):
        let round3SSE = """
        data: {"choices":[{"delta":{"content":"Steered follow-up done."}}]}

        data: [DONE]
        """

        let transport = M2MockHTTPTransport(handlers: [
            { req in (Data(round1SSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) },
            { req in (Data(round2SSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) },
            { req in (Data(round3SSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) },
        ])

        let orchestrator = ACPOrchestrator(
            llmClient: UnifiedLLMClient(transport: transport),
            permissionPolicy: ACPPermissionPolicy(protectedDBURL: tempWorktree.appendingPathComponent("db")),
            toolExecutor: { call, _ in
                ACPToolExecutionOutput(
                    toolKind: .gitCommand,
                    title: call.name,
                    outputSummary: "Pushed origin/main",
                    diffPatch: nil,
                    status: "completed"
                )
            }
        )

        let provider = LLMProviderConfig(
            kind: .openAI,
            displayName: "OpenAI",
            baseURL: "https://api.openai.com/v1",
            defaultModel: "gpt-5",
            isLANEndpoint: false,
            keychainTag: "oai"
        )

        orchestrator.sendPrompt("Push my branch", provider: provider, apiKey: "sk-test", worktreeRoot: tempWorktree.path)

        // Wait until orchestrator pauses for permission
        for _ in 0..<50 {
            if orchestrator.state == .waitingPermission { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(orchestrator.state == .waitingPermission)
        #expect(orchestrator.pendingPermission?.toolKind == .gitCommand)

        // Queue a mid-turn steer while paused
        orchestrator.sendPrompt("Also verify status", provider: provider, apiKey: "sk-test", worktreeRoot: tempWorktree.path)
        #expect(orchestrator.queuedPrompts == ["Also verify status"])

        // Approve once -> resumes tool, completes turn 1, drains steered turn 2
        orchestrator.respondToPermission(.approveOnce)

        for _ in 0..<100 {
            if orchestrator.state == .idle { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(orchestrator.state == .idle)
        #expect(orchestrator.queuedPrompts.isEmpty)
        #expect(orchestrator.messages.contains(where: { $0.role == .assistant && $0.content.contains("Done pushing.") }))
        #expect(orchestrator.messages.contains(where: { $0.role == .assistant && $0.content.contains("Steered follow-up done.") }))

        // Cancel clears state cleanly
        orchestrator.cancel()
        #expect(orchestrator.state == .cancelled)
    }

    @MainActor
    @Test("ACPOrchestrator cloudConsentChecker blocks non-LAN request without HTTP traffic when false and allows LAN")
    func cloudConsentGuardBlocksNonLANWithoutHTTP() async throws {
        let tempWorktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-m2-consent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWorktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempWorktree) }

        let lanSSE = "data: {\"choices\":[{\"delta\":{\"content\":\"LAN_OK\"}}]}\n\ndata: [DONE]\n\n"
        let transport = M2MockHTTPTransport(handlers: [
            { req in (Data(lanSSE.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) },
        ])

        let orchestrator = ACPOrchestrator(
            llmClient: UnifiedLLMClient(transport: transport),
            permissionPolicy: ACPPermissionPolicy(protectedDBURL: tempWorktree.appendingPathComponent("db"))
        )
        orchestrator.cloudConsentChecker = { _ in false }

        let cloudProvider = LLMProviderConfig(
            kind: .openAI,
            displayName: "OpenAI",
            baseURL: "https://api.openai.com/v1",
            defaultModel: "gpt-5",
            isLANEndpoint: false,
            keychainTag: "oai"
        )
        orchestrator.sendPrompt("Hello cloud", provider: cloudProvider, apiKey: "sk-test", worktreeRoot: tempWorktree.path)

        for _ in 0..<50 {
            if orchestrator.state == .failed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(orchestrator.state == .failed)
        #expect(orchestrator.lastErrorMessage?.contains("Third-party AI data sharing consent is required for OpenAI") == true)

        // LAN endpoint bypasses cloudConsentChecker and consumes the single mock HTTP handler
        let lanProvider = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Ollama LAN",
            baseURL: "http://mac-studio.local:11434/v1",
            defaultModel: "qwen2.5-coder",
            isLANEndpoint: true,
            keychainTag: "lan",
            allowPlaintextLAN: true
        )
        orchestrator.sendPrompt("Hello LAN", provider: lanProvider, apiKey: nil, worktreeRoot: tempWorktree.path)

        for _ in 0..<50 {
            if orchestrator.state == .idle { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(orchestrator.state == .idle)
        #expect(orchestrator.messages.contains(where: { $0.role == .assistant && $0.content.contains("LAN_OK") }))
    }

    @Test("ACPPermissionPolicy hard-denies .git/hooks writes, gates .git/ metadata mutations, and safely scans case ... esac")
    func gitHooksHardeningGitMetadataGatingAndCaseEsacScanner() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-acp-hardening-\(UUID().uuidString)", isDirectory: true)
        let dbDir = tempRoot.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        let worktreeDir = tempRoot.appendingPathComponent("worktree", isDirectory: true)
        let hooksDir = worktreeDir.appendingPathComponent(".git/hooks", isDirectory: true)
        let nestedHooksDir = worktreeDir.appendingPathComponent("subrepo/.git/hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hooksDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nestedHooksDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let policy = ACPPermissionPolicy(protectedDBURL: dbDir)

        // 1. `.git/hooks` hard `.deny` (even in `.yolo` mode) across shell mutations, redirections, and file write tools
        policy.setApprovalMode(.yolo)

        let deniedHooksCommands = [
            "echo evil > .git/hooks/pre-commit",
            "echo evil >> .git/hooks/pre-commit",
            "ls missing 2> .git/hooks/pre-commit",
            "echo evil &> .git/hooks/pre-commit",
            "echo evil > subrepo/.git/hooks/post-merge",
            "cp payload.sh .git/hooks/pre-commit",
            "mv payload.sh .git/hooks/pre-commit",
            "mv .git/hooks/pre-commit backup.sh",
            "rm .git/hooks/pre-commit",
            "mkdir .git/hooks/nested",
            "touch .git/hooks/post-checkout",
            "echo evil | tee .git/hooks/pre-push",
            "sed -i 's/a/b/' .git/hooks/pre-commit",
            "sed -i '' 's/a/b/' .git/hooks/pre-commit",
            "find .git/hooks -delete",
            "dd if=/dev/zero of=.git/hooks/pre-commit",
            "ln -s /bin/sh .git/hooks/pre-commit",
            "chmod +x .git/hooks/pre-commit",
            "case \"$x\" in *) echo ok ;; esac > .git/hooks/pre-commit",
        ]
        for cmd in deniedHooksCommands {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: cmd),
                worktreeRoot: worktreeDir.path
            )
            if case .deny = eval.decision {
                // expected
            } else {
                Issue.record("Expected hard .deny in .yolo mode for `\(cmd)`, got \(eval.decision)")
            }
        }

        for toolKind in [ACPToolKind.writeFile, .editFileHashline] {
            let toolEval = policy.evaluate(
                ACPActionDescriptor(toolKind: toolKind, targetPath: ".git/hooks/pre-commit"),
                worktreeRoot: worktreeDir.path
            )
            if case .deny = toolEval.decision {
                // expected
            } else {
                Issue.record("Expected hard .deny for \(toolKind) on .git/hooks/pre-commit, got \(toolEval.decision)")
            }
        }

        // Read-only access to `.git/HEAD` and `.git/hooks/pre-commit` remains allowed
        let readHead = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: ".git/HEAD"),
            worktreeRoot: worktreeDir.path
        )
        #expect(readHead.decision == .autoApprove)

        // 2. Non-`git` shell mutations targeting any `.git/` path are hard-denied (inviolable, even in `.yolo` mode)
        policy.setApprovalMode(.write)
        policy.recordApproval(for: .runShell, response: .approveForWorktree, worktreeRoot: worktreeDir.path)
        policy.recordApproval(for: .gitCommand, response: .approveForWorktree, worktreeRoot: worktreeDir.path)

        let readHeadShell = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "cat .git/HEAD"),
            worktreeRoot: worktreeDir.path
        )
        #expect(readHeadShell.decision == .autoApprove)

        for gitMetaCmd in [
            "echo '[core]' > .git/config",
            "rm .git/index",
            "sed -i 's/a/b/' .git/config",
        ] {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: gitMetaCmd),
                worktreeRoot: worktreeDir.path
            )
            if case .deny = eval.decision {
                // expected
            } else {
                Issue.record("Expected hard .deny for `\(gitMetaCmd)`, got \(eval.decision)")
            }
        }

        // Legitimate `git config` on `.gitCommand` (and via shell delegation) remains unaffected
        let gitConfigDirect = policy.evaluate(
            ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git config user.name \"VibeArbor\""),
            worktreeRoot: worktreeDir.path
        )
        #expect(gitConfigDirect.decision == .autoApprove)
        #expect(gitConfigDirect.isDestructive == false)

        let gitConfigShell = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "git config user.name \"VibeArbor\""),
            worktreeRoot: worktreeDir.path
        )
        #expect(gitConfigShell.decision == .autoApprove)
        #expect(gitConfigShell.isDestructive == false)

        // 3. `case ... esac` scanner avoids false path escapes on `/api/*)` while scanning all arm bodies
        policy.resetApprovals(forWorktree: worktreeDir.path)
        let allowedCases = [
            "case \"$x\" in /api/*) echo ok ;; esac",
            "case /api/users in (/api/* | /v2/*) echo ok ;; empty) ;; *) echo fallback; esac",
        ]
        for cmd in allowedCases {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: cmd),
                worktreeRoot: worktreeDir.path
            )
            #expect(eval.decision == .autoApprove, "Expected autoApprove for `\(cmd)`, got \(eval.decision)")
        }

        for deniedCase in [
            "case \"$x\" in *) cat /etc/passwd ;; esac",
            "case \"$(cat /etc/passwd)\" in *) echo ok ;; esac",
            "case \"$x\" in $(cat /etc/passwd)) echo ok ;; esac",
        ] {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: deniedCase),
                worktreeRoot: worktreeDir.path
            )
            if case .deny = eval.decision {
                // expected
            } else {
                Issue.record("Expected .deny for `\(deniedCase)`, got \(eval.decision)")
            }
        }

        let destructiveCase = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "case \"$x\" in /api/*) echo ok ;; *) rm -rf src ;; esac"),
            worktreeRoot: worktreeDir.path
        )
        #expect(destructiveCase.isDestructive == true)
        if case .requireUserConfirmation = destructiveCase.decision {
            // expected
        } else {
            Issue.record("Expected destructive confirmation for `case ... rm -rf src`, got \(destructiveCase.decision)")
        }

        // 4. Review regressions (B1 case-insensitive, B2 wrappers/grouping/find -delete, B3 mv/rm/cp .git)
        policy.setApprovalMode(.yolo)
        let reviewDeniedInYolo = [
            // B1: case-insensitive .git/hooks
            "echo evil > .git/HOOKS/pre-commit",
            "touch .GIT/HOOKS/evil",
            "echo evil > subrepo/.GIT/Hooks/post-merge",
            // B2: compound prefixes, subshells, wrappers, find -delete
            "{ rm .git/hooks/pre-commit; }",
            "(rm .git/hooks/pre-commit)",
            "! touch .git/hooks/pre-commit",
            "if true; then cp payload.sh .git/hooks/pre-commit; fi",
            "env cp payload.sh .git/hooks/pre-commit",
            "env -i -u PATH FOO=bar cp payload.sh .git/hooks/pre-commit",
            "time -p nohup nice -n 5 rm .git/hooks/pre-commit",
            "(echo evil > .git/hooks/pre-commit)",
            "find . -name pre-commit -delete",
            "find .git -delete",
            "find subrepo -delete",
            // B3: directory-rename mv/cp into .git and rm/mv of .git or dir containing .git/hooks
            "mv staged subrepo/.git",
            "mv staged subrepo/.GIT",
            "cp -r staged subrepo/.git",
            "rm -rf .git",
            "mv .git .git_backup",
            "rm -rf subrepo",
        ]
        for cmd in reviewDeniedInYolo {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: cmd),
                worktreeRoot: worktreeDir.path
            )
            if case .deny = eval.decision {
                // expected
            } else {
                Issue.record("Expected hard .deny in .yolo mode for `\(cmd)`, got \(eval.decision)")
            }
        }

        // `find ... -name .git -prune ... -delete` is not a .git/hooks violation (only normal destructive confirmation outside .yolo)
        policy.setApprovalMode(.write)
        let prunedFindDelete = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "find . -name .git -prune -o -name '*.tmp' -delete"),
            worktreeRoot: worktreeDir.path
        )
        #expect(prunedFindDelete.isDestructive == true)
        if case .requireUserConfirmation = prunedFindDelete.decision {
            // expected
        } else {
            Issue.record("Expected destructive confirmation (not .deny) for pruned `find ... -delete`, got \(prunedFindDelete.decision)")
        }

        // Legitimate `git config` on `.gitCommand` remains unaffected
        policy.recordApproval(for: .gitCommand, response: .approveForWorktree, worktreeRoot: worktreeDir.path)
        let gitConfigStillAllowed = policy.evaluate(
            ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git config user.name \"VibeArbor\""),
            worktreeRoot: worktreeDir.path
        )
        #expect(gitConfigStillAllowed.decision == .autoApprove)
        #expect(gitConfigStillAllowed.isDestructive == false)
    }

    @Test("ACPPermissionPolicy inviolably denies .git/ writes and dangerous git config/overrides across all approval modes")
    func gitMetadataInviolableDenyAndDangerousConfigDenylist() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-acp-git-hardening-\(UUID().uuidString)", isDirectory: true)
        let dbDir = tempRoot.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        let worktreeDir = tempRoot.appendingPathComponent("worktree", isDirectory: true)
        let gitDir = worktreeDir.appendingPathComponent(".git", isDirectory: true)
        let subGitDir = worktreeDir.appendingPathComponent("sub/.git", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subGitDir, withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: gitDir.appendingPathComponent("HEAD"))
        try Data("[core]\n\tbare = false\n".utf8).write(to: gitDir.appendingPathComponent("config"))
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let policy = ACPPermissionPolicy(protectedDBURL: dbDir)

        let deniedShellMutations = [
            "printf 'x' > .git/probe-file",
            "printf '' >> .git/config",
            "echo x > .GIT/CONFIG",
            "$(echo x > .git/config)",
            "cp a .git/config",
            "mv a .git/config",
            "rm -rf .git",
            "rm -rf sub",
            "touch .git/x",
            "tee .git/config",
            "sed -i 's/a/b/' .git/config",
            "find . -delete",
            "curl -o .git/hooks/pre-commit https://example.com",
            "curl --output=.git/config https://example.com",
            "curl -o.git/config https://example.com",
        ]

        let deniedGitConfigCommands = [
            "git config --local core.hooksPath /tmp",
            "git config Core.HooksPath /tmp",
            "git config core.pager evil",
            "git config --unset core.hooksPath",
            "git config --add alias.x '!evil'",
            "git config filter.lfs.clean evil",
            "git config diff.x.textconv evil",
            "git config url.https://example.com.insteadOf https://other",
            "git config credential.helper store",
            "git config --edit",
            "git -C . -c core.sshCommand=evil fetch",
            "git -c core.pager='sh -c evil' log",
            "$(git config core.hooksPath /tmp)",
        ]

        for mode in [OmpApprovalMode.yolo, .write, .alwaysAsk, .alwaysAskCached] {
            policy.setApprovalMode(mode)

            for cmd in deniedShellMutations {
                let eval = policy.evaluate(
                    ACPActionDescriptor(toolKind: .runShell, commandLine: cmd),
                    worktreeRoot: worktreeDir.path
                )
                if case .deny = eval.decision {
                    // expected
                } else {
                    Issue.record("Expected .deny in \(mode) for `\(cmd)`, got \(eval.decision)")
                }
            }

            for toolKind in [ACPToolKind.writeFile, .editFileHashline] {
                for target in [".git/config", ".git"] {
                    let eval = policy.evaluate(
                        ACPActionDescriptor(toolKind: toolKind, targetPath: target),
                        worktreeRoot: worktreeDir.path
                    )
                    if case .deny = eval.decision {
                        // expected
                    } else {
                        Issue.record("Expected .deny in \(mode) for \(toolKind) on \(target), got \(eval.decision)")
                    }
                }
            }

            for cmd in deniedGitConfigCommands {
                let shellEval = policy.evaluate(
                    ACPActionDescriptor(toolKind: .runShell, commandLine: cmd),
                    worktreeRoot: worktreeDir.path
                )
                if case .deny = shellEval.decision {
                    // expected
                } else {
                    Issue.record("Expected .deny in \(mode) for .runShell `\(cmd)`, got \(shellEval.decision)")
                }

                if !cmd.hasPrefix("$(") {
                    let gitEval = policy.evaluate(
                        ACPActionDescriptor(toolKind: .gitCommand, commandLine: cmd),
                        worktreeRoot: worktreeDir.path
                    )
                    if case .deny = gitEval.decision {
                        // expected
                    } else {
                        Issue.record("Expected .deny in \(mode) for .gitCommand `\(cmd)`, got \(gitEval.decision)")
                    }
                }
            }
        }

        // Verify curl -o .git/hooks/... still preserves explicit `.git/hooks` message
        policy.setApprovalMode(.yolo)
        let curlHooks = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "curl -o .git/hooks/pre-commit https://example.com"),
            worktreeRoot: worktreeDir.path
        )
        if case let .deny(reason) = curlHooks.decision {
            #expect(reason.contains(".git/hooks"))
        } else {
            Issue.record("Expected .deny for curl -o .git/hooks/pre-commit, got \(curlHooks.decision)")
        }

        // Allowed operations in `.yolo` and `.write`
        for mode in [OmpApprovalMode.yolo, .write] {
            policy.setApprovalMode(mode)
            for cmd in ["git -c core.pager=cat log", "git -c core.pager=less log"] {
                let eval = policy.evaluate(
                    ACPActionDescriptor(toolKind: .gitCommand, commandLine: cmd),
                    worktreeRoot: worktreeDir.path
                )
                #expect(eval.decision == .autoApprove, "Expected autoApprove in \(mode) for `\(cmd)`")
            }

            for readCmd in ["cat .git/HEAD", "cat .git/config"] {
                let eval = policy.evaluate(
                    ACPActionDescriptor(toolKind: .runShell, commandLine: readCmd),
                    worktreeRoot: worktreeDir.path
                )
                #expect(eval.decision == .autoApprove, "Expected autoApprove in \(mode) for `\(readCmd)`")
            }
        }

        // `git config --get user.name` and `git config --list`
        policy.setApprovalMode(.yolo)
        for readGitCmd in ["git config --get user.name", "git config --list"] {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .gitCommand, commandLine: readGitCmd),
                worktreeRoot: worktreeDir.path
            )
            #expect(eval.decision == .autoApprove, "Expected autoApprove in .yolo for `\(readGitCmd)`")
        }

        // Safe write `git config --local user.name Alice`: `.autoApprove` in `.yolo`, `.requireUserConfirmation` in `.write`
        let safeWriteCmd = "git config --local user.name Alice"
        policy.setApprovalMode(.yolo)
        #expect(
            policy.evaluate(
                ACPActionDescriptor(toolKind: .gitCommand, commandLine: safeWriteCmd),
                worktreeRoot: worktreeDir.path
            ).decision == .autoApprove
        )
        policy.setApprovalMode(.write)
        let writeModeSafeConfig = policy.evaluate(
            ACPActionDescriptor(toolKind: .gitCommand, commandLine: safeWriteCmd),
            worktreeRoot: worktreeDir.path
        )
        if case .requireUserConfirmation = writeModeSafeConfig.decision {
            // expected
        } else {
            Issue.record("Expected .requireUserConfirmation in .write for `\(safeWriteCmd)`, got \(writeModeSafeConfig.decision)")
        }
    }

    @Test("ACPPermissionPolicy closes parseFailed, git config -f, xargs git config, find -delete order, and curl -c/--trace bypasses in .yolo")
    func gitHardeningReviewBypassFixes() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-acp-review-bypass-\(UUID().uuidString)", isDirectory: true)
        let dbDir = tempRoot.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        let worktreeDir = tempRoot.appendingPathComponent("worktree", isDirectory: true)
        let gitDir = worktreeDir.appendingPathComponent(".git", isDirectory: true)
        let subrepoGitDir = worktreeDir.appendingPathComponent("subrepo/.git", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subrepoGitDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let policy = ACPPermissionPolicy(protectedDBURL: dbDir)
        policy.setApprovalMode(.yolo)

        let deniedInYolo: [(ACPToolKind, String)] = [
            // 1. parseFailed fallbacks
            (.runShell, "rm -rf subrepo 'unclosed"),
            (.runShell, "mv subrepo dst \\"),
            (.runShell, "find . -delete 'unclosed"),
            // 2a. git config -f / --file targeting non-config .git path
            (.runShell, "git config --file .git/hooks/pre-commit user.name Alice"),
            (.runShell, "git config -f.git/hooks/pre-commit user.name Alice"),
            (.runShell, "git config --file=.git/HEAD user.name Alice"),
            // 2b. xargs git config <dangerous_key>
            (.runShell, "echo /tmp/hooks | xargs git config core.hooksPath"),
            // 3. find -delete predicate order / clause bypasses
            (.runShell, "find . -delete -name .git -prune"),
            (.runShell, "find . -name .git -o -prune -delete"),
            // 4. curl -c / --cookie-jar / --trace / --trace-ascii
            (.runShell, "curl -c .git/hooks/x https://example.com"),
            (.runShell, "curl --cookie-jar=.git/config https://example.com"),
            (.runShell, "curl --trace=.git/config https://example.com"),
            (.runShell, "curl --trace-ascii .git/config https://example.com"),
        ]

        for (toolKind, cmd) in deniedInYolo {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: toolKind, commandLine: cmd),
                worktreeRoot: worktreeDir.path
            )
            if case .deny = eval.decision {
                // expected
            } else {
                Issue.record("Expected .deny in .yolo for `\(cmd)`, got \(eval.decision)")
            }
        }

        // Direct read-only `git config core.pager` remains allowed (not denied)
        for mode in [OmpApprovalMode.yolo, .write] {
            policy.setApprovalMode(mode)
            let directRead = policy.evaluate(
                ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git config core.pager"),
                worktreeRoot: worktreeDir.path
            )
            if case .deny = directRead.decision {
                Issue.record("Direct read-only `git config core.pager` must not be denied in \(mode)")
            }

            let shellRead = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: "git config core.pager"),
                worktreeRoot: worktreeDir.path
            )
            if case .deny = shellRead.decision {
                Issue.record("Direct read-only shell `git config core.pager` must not be denied in \(mode)")
            }

            let standardFileRead = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: "git config --get --file .git/config user.name"),
                worktreeRoot: worktreeDir.path
            )
            if case .deny = standardFileRead.decision {
                Issue.record("Read-only `git config --get --file .git/config user.name` must not be denied in \(mode)")
            }
        }
    }
}

private final class M2MockHTTPTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

    private let lock = NSLock()
    private var handlers: [Handler]

    init(handlers: [Handler]) {
        self.handlers = handlers
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let handler = lock.withLock {
            handlers.isEmpty ? nil : handlers.removeFirst()
        }
        guard let handler else {
            throw ForgeError.invalidResponse
        }
        return try handler(request)
    }
}
