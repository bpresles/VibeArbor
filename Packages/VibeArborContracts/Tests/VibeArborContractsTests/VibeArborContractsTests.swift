import Foundation
import Testing
@testable import VibeArborContracts

@Suite("VibeArborContracts")
struct VibeArborContractsTests {
    private let gibibyte: UInt64 = 1_073_741_824

    @Test("MemoryTier classifies boundary thresholds and worker caps")
    func memoryTierClassificationAndWorkerCaps() {
        #expect(MemoryTier.classify(physicalMemoryBytes: 8 * gibibyte) == .standard8GB)
        #expect(MemoryTier.classify(physicalMemoryBytes: 10 * gibibyte - 1) == .standard8GB)
        #expect(MemoryTier.classify(physicalMemoryBytes: 10 * gibibyte) == .high12PlusGB)
        #expect(MemoryTier.classify(physicalMemoryBytes: 12_000_000_000) == .high12PlusGB)
        #expect(MemoryTier.classify(physicalMemoryBytes: 14 * gibibyte - 1) == .high12PlusGB)
        #expect(MemoryTier.classify(physicalMemoryBytes: 14 * gibibyte) == .max16PlusGB)
        #expect(MemoryTier.classify(physicalMemoryBytes: 16 * gibibyte) == .max16PlusGB)

        #expect(MemoryTier.standard8GB.recommendedMaxHeavyWorkers == 2)
        #expect(MemoryTier.high12PlusGB.recommendedMaxHeavyWorkers == 5)
        #expect(MemoryTier.max16PlusGB.recommendedMaxHeavyWorkers == 6)
    }

    @Test("MemorySnapshot Codable round-trip preserves fields")
    func memorySnapshotCodableRoundTrip() throws {
        let timestamp = Date(timeIntervalSince1970: 1_766_930_000)
        let snapshot = MemorySnapshot(
            physicalMemoryBytes: 16 * gibibyte,
            availableMemoryBytes: 9 * gibibyte,
            timestamp: timestamp
        )
        #expect(snapshot.tier == .max16PlusGB)
        #expect(snapshot.recommendedMaxHeavyWorkers == 6)

        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(MemorySnapshot.self, from: data)
        #expect(decoded == snapshot)
    }

    @Test("ToolchainDescriptor and ExecutionBackend Codable round-trips")
    func toolchainContractsCodableRoundTrip() throws {
        let backends: [ExecutionBackend] = [
            .extensionWorker(.bun),
            .extensionWorker(.agent),
            .extensionWorker(.git),
            .inProcessBuiltin,
            .wasiWebKitWorker,
        ]

        let descriptors = backends.enumerated().map { index, backend in
            ToolchainDescriptor(
                id: "toolchain-\(index)",
                version: "1.0.\(index)",
                exposedCommands: ["cmd-\(index)", "alias-\(index)"],
                backend: backend
            )
        }

        let data = try JSONEncoder().encode(descriptors)
        let decoded = try JSONDecoder().decode([ToolchainDescriptor].self, from: data)
        #expect(decoded == descriptors)
    }

    @Test("WorkspaceConfig and ACPPermissionDecision Codable round-trips")
    func workspaceConfigAndPermissionDecisionRoundTrip() throws {
        let config = WorkspaceConfig(
            source: .paradev,
            install: CommandSectionConfig(run: ["bun install"], cwd: "."),
            setup: CommandSectionConfig(run: ["bun run db:migrate"], cwd: "apps/api"),
            archive: CommandSectionConfig(run: ["echo archived"]),
            terminals: [
                "dev": TerminalConfig(run: "bun run dev", cwd: "apps/web", isDefault: true),
                "agent": TerminalConfig(run: "omp", isDefault: false),
            ],
            ports: [
                "web": PortConfig(defaultPort: 3000, label: "Web App", preview: true),
                "api": PortConfig(defaultPort: 8787, label: nil, preview: false),
            ]
        )

        let configData = try JSONEncoder().encode(config)
        let decodedConfig = try JSONDecoder().decode(WorkspaceConfig.self, from: configData)
        #expect(decodedConfig == config)

        let decisions: [ACPPermissionDecision] = [
            .autoApprove,
            .requireUserConfirmation(reason: "git push --force"),
            .deny(reason: "Access outside worktree container"),
        ]

        let decisionsData = try JSONEncoder().encode(decisions)
        let decodedDecisions = try JSONDecoder().decode([ACPPermissionDecision].self, from: decisionsData)
        #expect(decodedDecisions == decisions)
    }

    @Test("BunWorkerXPCProtocol builds a valid NSXPCInterface")
    func bunWorkerXPCInterfaceCreation() {
        let interface = makeBunWorkerXPCInterface()
        #expect(protocol_isEqual(interface.protocol, BunWorkerXPCProtocol.self))
        #expect(NSStringFromProtocol(interface.protocol) == "VABunWorkerXPCProtocol")

        let runSelector = #selector(BunWorkerXPCProtocol.runCommand(argv:cwd:env:reply:))
        let argvClasses = interface.classes(for: runSelector, argumentIndex: 0, ofReply: false)
        #expect(argvClasses.contains { ($0 as? AnyClass) === NSArray.self })
        #expect(argvClasses.contains { ($0 as? AnyClass) === NSString.self })

        let envClasses = interface.classes(for: runSelector, argumentIndex: 2, ofReply: false)
        #expect(envClasses.contains { ($0 as? AnyClass) === NSDictionary.self })
        #expect(envClasses.contains { ($0 as? AnyClass) === NSString.self })
    }

    @Test("GitContracts Codable round-trips and GitWorkerXPCProtocol interface")
    func gitContractsAndXPCInterface() throws {
        let change = GitFileChange(path: "Sources/App.swift", status: .modified, staged: true)
        #expect(change.id == "S:Sources/App.swift")
        let unstaged = GitFileChange(path: "README.md", status: .untracked, staged: false)
        #expect(unstaged.id == "U:README.md")

        let status = GitRepoStatus(
            branch: "main",
            headOID: "abc123def456",
            isDetached: false,
            changes: [change, unstaged]
        )
        let statusData = try JSONEncoder().encode(status)
        #expect(try JSONDecoder().decode(GitRepoStatus.self, from: statusData) == status)

        let diff = GitDiffEntry(
            path: "Sources/New.swift",
            oldPath: "Sources/Old.swift",
            patch: "@@ -1 +1 @@\n-old\n+new\n",
            additions: 1,
            deletions: 1
        )
        #expect(diff.id == "Sources/New.swift")
        let diffData = try JSONEncoder().encode(diff)
        #expect(try JSONDecoder().decode(GitDiffEntry.self, from: diffData) == diff)

        let worktree = GitWorktreeInfo(
            name: "feat-m1",
            path: "/var/worktrees/feat-m1",
            branch: "feat/m1",
            headOID: "deadbeef",
            isMain: false,
            isLocked: true
        )
        #expect(worktree.id == "/var/worktrees/feat-m1")
        let wtData = try JSONEncoder().encode(worktree)
        #expect(try JSONDecoder().decode(GitWorktreeInfo.self, from: wtData) == worktree)

        let output = GitCommandOutput(exitCode: 0, stdout: "ok", stderr: "")
        let outData = try JSONEncoder().encode(output)
        #expect(try JSONDecoder().decode(GitCommandOutput.self, from: outData) == output)

        let interface = makeGitWorkerXPCInterface()
        #expect(protocol_isEqual(interface.protocol, GitWorkerXPCProtocol.self))
        #expect(NSStringFromProtocol(interface.protocol) == "VAGitWorkerXPCProtocol")

        let runSelector = #selector(
            GitWorkerXPCProtocol.runGitCLI(
                argv:cwd:sshPrivateKeyPEM:sshPublicKey:httpsUsername:httpsToken:reply:
            )
        )
        let argvClasses = interface.classes(for: runSelector, argumentIndex: 0, ofReply: false)
        #expect(argvClasses.contains { ($0 as? AnyClass) === NSArray.self })
        #expect(argvClasses.contains { ($0 as? AnyClass) === NSString.self })
    }

    @Test("Git history contracts Codable round-trips and Rust JSON schema compatibility")
    func gitHistoryContractsRoundTrip() throws {
        let refsJSON = Data("""
        {
          "headOID": "0123456789abcdef0123456789abcdef01234567",
          "headBranch": "main",
          "isDetached": false,
          "refs": [
            {
              "name": "main",
              "fullName": "refs/heads/main",
              "kind": "localBranch",
              "targetOID": "0123456789abcdef0123456789abcdef01234567",
              "shortOID": "0123456",
              "isCurrent": true,
              "remoteName": null
            },
            {
              "name": "origin/main",
              "fullName": "refs/remotes/origin/main",
              "kind": "remoteBranch",
              "targetOID": "0123456789abcdef0123456789abcdef01234567",
              "shortOID": "0123456",
              "isCurrent": false,
              "remoteName": "origin"
            },
            {
              "name": "v1.0.0",
              "fullName": "refs/tags/v1.0.0",
              "kind": "tag",
              "targetOID": "fedcba9876543210fedcba9876543210fedcba98",
              "shortOID": "fedcba9",
              "isCurrent": false,
              "remoteName": null
            }
          ]
        }
        """.utf8)

        let snapshot = try JSONDecoder().decode(GitRefsSnapshot.self, from: refsJSON)
        #expect(snapshot.headBranch == "main")
        #expect(snapshot.refs.count == 3)
        #expect(snapshot.refs[0].kind == .localBranch)
        #expect(snapshot.refs[1].remoteName == "origin")
        #expect(snapshot.refs[2].kind == .tag)
        let reencodedRefs = try JSONEncoder().encode(snapshot)
        #expect(try JSONDecoder().decode(GitRefsSnapshot.self, from: reencodedRefs) == snapshot)

        let pageJSON = Data("""
        {
          "commits": [
            {
              "oid": "0123456789abcdef0123456789abcdef01234567",
              "shortOID": "0123456",
              "parentOIDs": ["fedcba9876543210fedcba9876543210fedcba98"],
              "subject": "feat: add git history",
              "body": "Detailed body",
              "authorName": "Dev",
              "authorEmail": "dev@example.com",
              "authorTimestamp": 1700000100,
              "committerTimestamp": 1700000200,
              "refs": [
                {
                  "name": "HEAD",
                  "fullName": "HEAD",
                  "kind": "head",
                  "isCurrent": true
                }
              ]
            }
          ],
          "hasMore": true,
          "nextSkip": 1,
          "headOID": "0123456789abcdef0123456789abcdef01234567"
        }
        """.utf8)

        let page = try JSONDecoder().decode(GitCommitPage.self, from: pageJSON)
        #expect(page.commits.count == 1)
        #expect(page.hasMore)
        #expect(page.nextSkip == 1)
        #expect(page.commits[0].id == page.commits[0].oid)
        #expect(page.commits[0].refs[0].kind == .head)
        let reencodedPage = try JSONEncoder().encode(page)
        #expect(try JSONDecoder().decode(GitCommitPage.self, from: reencodedPage) == page)

        let detail = GitCommitDetail(
            commit: page.commits[0],
            files: [
                GitDiffEntry(path: "Sources/A.swift", oldPath: nil, patch: "@@ -1 +1 @@\n+hi\n", additions: 1, deletions: 0)
            ],
            truncated: false
        )
        let detailData = try JSONEncoder().encode(detail)
        #expect(try JSONDecoder().decode(GitCommitDetail.self, from: detailData) == detail)

        let query = GitHistoryQuery(refFilter: "main", allRefs: false, sortMode: .firstParent, skip: 20, limit: 50)
        #expect(GitCommitSortMode.date.rawValue == 0)
        #expect(GitCommitSortMode.topological.rawValue == 1)
        #expect(GitCommitSortMode.firstParent.rawValue == 2)
        let queryData = try JSONEncoder().encode(query)
        #expect(try JSONDecoder().decode(GitHistoryQuery.self, from: queryData) == query)

        // Detached / unborn GitRefsSnapshot JSON (headBranch: null, headOID: null, isDetached: true)
        let detachedUnbornJSON = Data("""
        {
          "headOID": null,
          "headBranch": null,
          "isDetached": true,
          "refs": []
        }
        """.utf8)
        let detachedSnapshot = try JSONDecoder().decode(GitRefsSnapshot.self, from: detachedUnbornJSON)
        #expect(detachedSnapshot.headOID == nil)
        #expect(detachedSnapshot.headBranch == nil)
        #expect(detachedSnapshot.isDetached)
        #expect(detachedSnapshot.refs.isEmpty)

        // GitCommitDetail JSON with truncated: true and oldPath populated
        let truncatedDetailJSON = Data("""
        {
          "commit": {
            "oid": "0123456789abcdef0123456789abcdef01234567",
            "shortOID": "0123456",
            "parentOIDs": [],
            "subject": "refactor: rename file",
            "body": "",
            "authorName": "Dev",
            "authorEmail": "dev@example.com",
            "authorTimestamp": 1700000100,
            "committerTimestamp": 1700000200,
            "refs": []
          },
          "files": [
            {
              "path": "Sources/NewName.swift",
              "oldPath": "Sources/OldName.swift",
              "patch": "@@ -1 +1 @@\\n-a\\n+b\\n",
              "additions": 1,
              "deletions": 1
            }
          ],
          "truncated": true
        }
        """.utf8)
        let decodedTruncatedDetail = try JSONDecoder().decode(GitCommitDetail.self, from: truncatedDetailJSON)
        #expect(decodedTruncatedDetail.truncated)
        #expect(decodedTruncatedDetail.files.count == 1)
        #expect(decodedTruncatedDetail.files[0].path == "Sources/NewName.swift")
        #expect(decodedTruncatedDetail.files[0].oldPath == "Sources/OldName.swift")
    }

    @Test("SSHContracts, ForgeContracts, and TerminalContracts Codable round-trips")
    func sshForgeAndTerminalContractsRoundTrip() throws {
        let now = Date(timeIntervalSince1970: 1_766_930_000)
        let sshKey = SSHKeyMetadata(
            id: UUID(),
            label: "iPad Pro M4",
            algorithm: .ed25519,
            publicKeyOpenSSH: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest test@ipad",
            fingerprintSHA256: "SHA256:abcdef123456",
            keychainTag: "app.vibearbor.ssh.1",
            requireBiometrics: true,
            createdAt: now
        )
        let sshData = try JSONEncoder().encode(sshKey)
        #expect(try JSONDecoder().decode(SSHKeyMetadata.self, from: sshData) == sshKey)

        let account = ForgeAccount(
            id: UUID(),
            kind: .github,
            hostURL: "https://github.com",
            username: "octocat",
            authMethod: .oauthDeviceFlow,
            keychainTag: "app.vibearbor.forge.github",
            createdAt: now
        )
        let accountData = try JSONEncoder().encode(account)
        #expect(try JSONDecoder().decode(ForgeAccount.self, from: accountData) == account)

        let repo = ForgeRepository(
            id: "12345",
            name: "VibeArbor",
            fullName: "octocat/VibeArbor",
            defaultBranch: "main",
            cloneURLHTTPS: "https://github.com/octocat/VibeArbor.git",
            cloneURLSSH: "git@github.com:octocat/VibeArbor.git",
            isPrivate: true
        )
        let repoData = try JSONEncoder().encode(repo)
        #expect(try JSONDecoder().decode(ForgeRepository.self, from: repoData) == repo)

        let pr = ForgePullRequest(
            id: 99,
            number: 42,
            title: "Implement M1 contracts",
            author: "octocat",
            sourceBranch: "feat/m1",
            targetBranch: "main",
            state: "open",
            webURL: "https://github.com/octocat/VibeArbor/pull/42",
            isDraft: false
        )
        let prData = try JSONEncoder().encode(pr)
        #expect(try JSONDecoder().decode(ForgePullRequest.self, from: prData) == pr)

        let deviceCodeJSON = Data("""
        {
          "device_code": "3584d83530557fdd1f46af8289938c8ef79f9dc5",
          "user_code": "WDJB-MJHT",
          "verification_uri": "https://github.com/login/device",
          "expires_in": 900,
          "interval": 5
        }
        """.utf8)
        let decodedDeviceCode = try JSONDecoder().decode(GitHubDeviceCodeResponse.self, from: deviceCodeJSON)
        #expect(decodedDeviceCode == GitHubDeviceCodeResponse(
            deviceCode: "3584d83530557fdd1f46af8289938c8ef79f9dc5",
            userCode: "WDJB-MJHT",
            verificationURI: "https://github.com/login/device",
            expiresIn: 900,
            interval: 5
        ))
        let reencodedDeviceCode = try JSONEncoder().encode(decodedDeviceCode)
        #expect(try JSONDecoder().decode(GitHubDeviceCodeResponse.self, from: reencodedDeviceCode) == decodedDeviceCode)

        let size = TerminalSize(cols: 120, rows: 40)
        let sizeData = try JSONEncoder().encode(size)
        #expect(try JSONDecoder().decode(TerminalSize.self, from: sizeData) == size)

        let shellResult = ShellExecutionResult(
            exitCode: 0,
            stdout: "/tmp\n",
            stderr: "",
            updatedCwd: "/tmp"
        )
        let shellData = try JSONEncoder().encode(shellResult)
        #expect(try JSONDecoder().decode(ShellExecutionResult.self, from: shellData) == shellResult)
    }

    @Test("ACPContracts Codable round-trips, JSON-RPC 2.0 frame, and AgentWorkerXPCProtocol interface")
    func acpContractsAndXPCInterface() throws {
        let now = Date(timeIntervalSince1970: 1_766_930_000)

        #expect(AgentInteractionMode.allCases == [.terminalTUI])
        #expect(AgentSessionState.allCases == [.queued, .idle, .running, .waitingPermission, .failed, .cancelled])
        #expect(ACPPermissionResponse.allCases == [.approveOnce, .approveForWorktree, .deny])
        #expect(ACPMessageRole.allCases == [.user, .assistant, .tool, .system])

        let request = ACPPermissionRequest(
            id: UUID(),
            sessionID: "sess-1",
            toolKind: .gitCommand,
            summary: "Run git push --force",
            detail: "git push --force origin feat/m2",
            targetPath: "/var/worktrees/feat-m2",
            isDestructive: true,
            createdAt: now
        )
        let reqData = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(ACPPermissionRequest.self, from: reqData) == request)

        let toolCall = ACPToolCallRecord(
            id: "tc-1",
            toolKind: .editFileHashline,
            title: "Edit App.swift",
            inputSummary: "lines 10-14",
            outputSummary: "Applied 1 edit",
            diffPatch: "@@ -10 +10 @@\n-old\n+new\n",
            status: "completed"
        )
        let message = ACPChatMessage(
            id: UUID(),
            role: .assistant,
            content: "Updated App.swift.",
            toolCalls: [toolCall],
            timestamp: now,
            isStreaming: false
        )
        let msgData = try JSONEncoder().encode(message)
        #expect(try JSONDecoder().decode(ACPChatMessage.self, from: msgData) == message)

        let requestFrame = ACPJSONRPCFrame(
            id: "rpc-1",
            method: "session/request_permission",
            paramsJSON: #"{"tool":"git_push"}"#
        )
        #expect(requestFrame.jsonrpc == "2.0")
        let reqFrameData = try JSONEncoder().encode(requestFrame)
        #expect(try JSONDecoder().decode(ACPJSONRPCFrame.self, from: reqFrameData) == requestFrame)

        let errorFrame = ACPJSONRPCFrame(
            id: "rpc-2",
            errorCode: -32602,
            errorMessage: "Invalid params"
        )
        let errFrameData = try JSONEncoder().encode(errorFrame)
        #expect(try JSONDecoder().decode(ACPJSONRPCFrame.self, from: errFrameData) == errorFrame)

        let interface = makeAgentWorkerXPCInterface()
        #expect(protocol_isEqual(interface.protocol, AgentWorkerXPCProtocol.self))
        #expect(NSStringFromProtocol(interface.protocol) == "VAAgentWorkerXPCProtocol")
    }

    @Test("LLMProviderContracts presets exclude on-device local LLMs and round-trip via Codable")
    func llmProviderContractsAndPresets() throws {
        let kinds = LLMProviderKind.allCases
        #expect(kinds.count == 6)
        #expect(!kinds.contains { $0.rawValue.localizedCaseInsensitiveContains("ondevice") || $0.rawValue.localizedCaseInsensitiveContains("mlx") || $0.rawValue.localizedCaseInsensitiveContains("coreml") })

        let presets = LLMProviderConfig.presetConfigs()
        #expect(presets.count == kinds.count)
        for preset in presets {
            #expect(preset.baseURL == preset.kind.defaultBaseURL)
            #expect(preset.defaultModel == preset.kind.defaultModel)
            #expect(preset.isLANEndpoint == (preset.kind == .customOpenAILAN))
            #expect(preset.allowPlaintextLAN == false)
        }

        let data = try JSONEncoder().encode(presets)
        #expect(try JSONDecoder().decode([LLMProviderConfig].self, from: data) == presets)
    }

    @Test("WASIContracts Codable round-trips")
    func wasiContractsRoundTrip() throws {
        let request = WASIExecutionRequest(
            moduleName: "esbuild-wasm",
            wasmBase64: "AGFzbQEAAAA=",
            args: ["--version"],
            env: ["NODE_ENV": "production"]
        )
        let reqData = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(WASIExecutionRequest.self, from: reqData) == request)

        let result = WASIExecutionResult(
            exitCode: 0,
            stdout: "0.25.0\n",
            stderr: "",
            durationMs: 12.5
        )
        let resData = try JSONEncoder().encode(result)
        #expect(try JSONDecoder().decode(WASIExecutionResult.self, from: resData) == result)

        let rewrite = BunShimRewrite(
            originalPackage: "esbuild",
            replacementPackage: "esbuild-wasm",
            reason: "Avoid native binary execution on iPadOS",
            usesWASIHost: true
        )
        let rewriteData = try JSONEncoder().encode(rewrite)
        #expect(try JSONDecoder().decode(BunShimRewrite.self, from: rewriteData) == rewrite)
    }

    @Test("SplitLayoutContracts nested SplitNode tree and layout state Codable round-trips")
    func splitLayoutContractsRoundTrip() throws {
        let pane1ID = UUID()
        let pane2ID = UUID()
        let pane3ID = UUID()
        let terminalID = UUID()
        let workspaceID = UUID()
        let mainTabID = UUID()
        let sidebarTabID = UUID()

        #expect(SplitDirection.row.rawValue == "row")
        #expect(SplitDirection.column.rawValue == "column")
        #expect(SplitInsertionDirection.left.rawValue == "left")
        #expect(SplitInsertionDirection.right.rawValue == "right")
        #expect(SplitInsertionDirection.up.rawValue == "up")
        #expect(SplitInsertionDirection.down.rawValue == "down")
        #expect(PaneKind.allCases == [.terminal, .omp, .editor, .changes, .gitHistory, .browser])
        let legacyEditorData = Data(#""editor""#.utf8)
        #expect(try JSONDecoder().decode(PaneKind.self, from: legacyEditorData) == .editor)
        let gitHistoryData = try JSONEncoder().encode(PaneKind.gitHistory)
        #expect(try JSONDecoder().decode(PaneKind.self, from: gitHistoryData) == .gitHistory)

        let p1 = PaneDescriptor(id: pane1ID, kind: .terminal, title: "Shell", terminalID: terminalID)
        let p2 = PaneDescriptor(id: pane2ID, kind: .editor, title: "App.swift", filePath: "Apps/App.swift")
        let p3 = PaneDescriptor(id: pane3ID, kind: .browser, title: "Preview", urlString: "http://127.0.0.1:3000")
        let p4 = PaneDescriptor(kind: .changes, title: "Changes")

        let nestedTree = SplitNode.split(
            direction: .row,
            ratio: 0.55,
            first: .pane(paneID: pane1ID),
            second: .split(
                direction: .column,
                ratio: 0.5,
                first: .pane(paneID: pane2ID),
                second: .pane(paneID: pane3ID)
            )
        )

        let mainTab = WorkspaceTabState(
            id: mainTabID,
            title: "Main",
            layout: nestedTree,
            panes: [p1, p2, p3]
        )
        let sidebarTab = WorkspaceTabState(
            id: sidebarTabID,
            title: "Changes",
            layout: .pane(paneID: p4.id),
            panes: [p4]
        )

        let layout = WorkspaceLayoutState(
            workspaceID: workspaceID,
            activeTabID: mainTabID,
            tabs: [mainTab],
            sidebar: SidebarLayoutState(
                open: true,
                fullScreen: false,
                activeTabID: sidebarTabID,
                tabs: [sidebarTab]
            )
        )

        let data = try JSONEncoder().encode(layout)
        let decoded = try JSONDecoder().decode(WorkspaceLayoutState.self, from: data)
        #expect(decoded == layout)
    }

    @Test("BrowserContracts Codable round-trips, badgeText, and ResponsiveViewportPreset sizes")
    func browserContractsRoundTrip() throws {
        let now = Date(timeIntervalSince1970: 1_766_930_000)

        #expect(BrowserConsoleLevel.log.badgeText == "LOG")
        #expect(BrowserConsoleLevel.info.badgeText == "INFO")
        #expect(BrowserConsoleLevel.warn.badgeText == "WARN")
        #expect(BrowserConsoleLevel.error.badgeText == "ERR")
        #expect(BrowserConsoleLevel.exception.badgeText == "EXC")

        let consoleEntry = BrowserConsoleEntry(
            id: UUID(),
            timestamp: now,
            level: .error,
            message: "Uncaught ReferenceError: foo is not defined"
        )
        let consoleData = try JSONEncoder().encode(consoleEntry)
        #expect(try JSONDecoder().decode(BrowserConsoleEntry.self, from: consoleData) == consoleEntry)

        let networkEntry = BrowserNetworkEntry(
            id: UUID(),
            timestamp: now,
            kind: .fetch,
            method: "POST",
            url: "http://127.0.0.1:3000/api/items",
            statusCode: 201,
            durationMs: 42,
            requestBodyPreview: #"{"name":"demo"}"#,
            responsePreview: #"{"id":1}"#,
            errorMessage: nil
        )
        let networkData = try JSONEncoder().encode(networkEntry)
        #expect(try JSONDecoder().decode(BrowserNetworkEntry.self, from: networkData) == networkEntry)

        let wsEntry = BrowserNetworkEntry(
            id: UUID(),
            timestamp: now,
            kind: .websocket,
            method: "GET",
            url: "ws://127.0.0.1:3000/hmr",
            errorMessage: "Connection closed"
        )
        let wsData = try JSONEncoder().encode(wsEntry)
        #expect(try JSONDecoder().decode(BrowserNetworkEntry.self, from: wsData) == wsEntry)

        #expect(ResponsiveViewportPreset.allCases == [.auto, .iPhone, .iPadSplit, .desktop])
        #expect(ResponsiveViewportPreset.auto.id == "auto")
        #expect(ResponsiveViewportPreset.auto.width == nil)
        #expect(ResponsiveViewportPreset.auto.height == nil)
        #expect(ResponsiveViewportPreset.iPhone.width == 390)
        #expect(ResponsiveViewportPreset.iPhone.height == 844)
        #expect(ResponsiveViewportPreset.iPadSplit.width == 504)
        #expect(ResponsiveViewportPreset.iPadSplit.height == 1024)
        #expect(ResponsiveViewportPreset.desktop.width == 1280)
        #expect(ResponsiveViewportPreset.desktop.height == 800)
        for preset in ResponsiveViewportPreset.allCases {
            #expect(!preset.displayName.isEmpty)
        }

        let paneID = UUID()
        let summary = BrowserPaneSummary(
            paneID: paneID,
            workspaceID: UUID(),
            title: "Dev Server",
            currentURL: "http://127.0.0.1:5173",
            allowLAN: true
        )
        #expect(summary.id == paneID)
        let summaryData = try JSONEncoder().encode(summary)
        #expect(try JSONDecoder().decode(BrowserPaneSummary.self, from: summaryData) == summary)
    }

    @Test("StoreKitContracts EntitlementStatus permissions and Codable round-trips")
    func storeKitContractsAndEntitlementPermissions() throws {
        #expect(VibeArborProductID.monthly.rawValue == "app.vibearbor.pro.monthly")
        #expect(VibeArborProductID.yearly.rawValue == "app.vibearbor.pro.yearly")
        #expect(VibeArborProductID.lifetime.rawValue == "app.vibearbor.pro.lifetime")
        #expect(VibeArborProductID.allCases.count == 3)

        let expiration = Date(timeIntervalSince1970: 1_768_140_000)
        let statuses: [EntitlementStatus] = [
            .activeTrial(productID: VibeArborProductID.monthly.rawValue, expirationDate: expiration, willAutoRenew: true),
            .activeSubscription(productID: VibeArborProductID.yearly.rawValue, expirationDate: expiration, willAutoRenew: false),
            .lifetimeUnlocked,
            .readAndExportOnly(reason: .trialNotStarted),
            .readAndExportOnly(reason: .subscriptionExpired),
            .readAndExportOnly(reason: .revoked),
            .readAndExportOnly(reason: .unverified),
        ]

        for status in statuses {
            #expect(!status.badgeText.isEmpty)
            switch status {
            case .activeTrial, .activeSubscription, .lifetimeUnlocked:
                #expect(status.canMutate == true)
                #expect(status.canExecute == true)
                #expect(status.isReadOnly == false)
            case .readAndExportOnly:
                #expect(status.canMutate == false)
                #expect(status.canExecute == false)
                #expect(status.isReadOnly == true)
            }
        }

        let data = try JSONEncoder().encode(statuses)
        let decoded = try JSONDecoder().decode([EntitlementStatus].self, from: data)
        #expect(decoded == statuses)
    }

    @Test("PersistenceContracts Codable round-trips")
    func persistenceContractsRoundTrip() throws {
        let now = Date(timeIntervalSince1970: 1_766_930_000)
        let projectID = UUID()
        let workspaceID = UUID()

        let project = ProjectRecord(
            id: projectID,
            name: "VibeArbor",
            rootPath: "/repos/VibeArbor",
            forgeKind: "github",
            forgeBaseURL: "https://github.com",
            remoteURL: "git@github.com:octocat/VibeArbor.git",
            defaultBranch: "main",
            createdAt: now
        )
        #expect(try JSONDecoder().decode(ProjectRecord.self, from: JSONEncoder().encode(project)) == project)

        let workspace = WorkspaceRecord(
            id: workspaceID,
            projectID: projectID,
            parentWorkspaceID: nil,
            name: "feat-m3",
            branch: "feat/m3",
            prNumber: 108,
            worktreePath: "/worktrees/feat-m3",
            tagsJSON: #"["ios","m3"]"#,
            allowLANServer: false,
            setupStatus: "ready",
            createdAt: now
        )
        #expect(try JSONDecoder().decode(WorkspaceRecord.self, from: JSONEncoder().encode(workspace)) == workspace)

        let sceneLayout = SceneLayoutRecord(
            sceneID: "scene-main-1",
            activeWorkspaceID: workspaceID,
            mainTabsJSON: #"[{"id":"tab1"}]"#,
            sidebarOpen: true,
            sidebarFullScreen: false,
            sidebarTabsJSON: "[]",
            updatedAt: now
        )
        #expect(sceneLayout.id == "scene-main-1")
        #expect(try JSONDecoder().decode(SceneLayoutRecord.self, from: JSONEncoder().encode(sceneLayout)) == sceneLayout)

        let session = AgentSessionRecord(
            id: UUID(),
            workspaceID: workspaceID,
            mode: "terminalTUI",
            providerID: UUID(),
            modelID: "claude-sonnet-4",
            state: "idle",
            transcriptPath: "/transcripts/s1.jsonl",
            updatedAt: now
        )
        #expect(try JSONDecoder().decode(AgentSessionRecord.self, from: JSONEncoder().encode(session)) == session)

        let terminal = TerminalRecord(
            id: UUID(),
            workspaceID: workspaceID,
            title: "dev",
            cwd: "/worktrees/feat-m3",
            workerUUID: "worker-1",
            listeningPortsJSON: "[3000,8787]",
            scrollbackPath: "/scrollback/t1.log",
            createdAt: now
        )
        #expect(try JSONDecoder().decode(TerminalRecord.self, from: JSONEncoder().encode(terminal)) == terminal)

        #expect(TaskStatus.allCases == [.todo, .inProgress, .done, .blocked])
        let task = TaskRecord(
            id: UUID(),
            projectID: projectID,
            workspaceID: workspaceID,
            title: "Implement M3.0",
            description: "Contracts and StoreKit policies",
            status: .inProgress,
            dependenciesJSON: "[]",
            updatedAt: now
        )
        #expect(try JSONDecoder().decode(TaskRecord.self, from: JSONEncoder().encode(task)) == task)
    }

    @Test("EditorContracts Codable round-trips")
    func editorContractsRoundTrip() throws {
        let diagnostic = EditorDiagnostic(
            id: UUID(),
            filePath: "Sources/Main.swift",
            line: 24,
            column: 9,
            severity: .warning,
            message: "Unused variable 'x'",
            source: "swiftc"
        )
        #expect(try JSONDecoder().decode(EditorDiagnostic.self, from: JSONEncoder().encode(diagnostic)) == diagnostic)

        let completion = EditorCompletionItem(
            id: "comp-1",
            label: "splitLayout",
            insertText: "splitLayout()",
            detail: "func splitLayout() -> SplitNode",
            kind: "function"
        )
        #expect(try JSONDecoder().decode(EditorCompletionItem.self, from: JSONEncoder().encode(completion)) == completion)

        let tab = EditorTabModel(
            id: UUID(),
            filePath: "Sources/Main.swift",
            displayName: "Main.swift",
            isDirty: true,
            cursorLine: 42
        )
        #expect(try JSONDecoder().decode(EditorTabModel.self, from: JSONEncoder().encode(tab)) == tab)
        #expect(tab.fileKind == .text)
        #expect(!tab.isMediaOnly)
        #expect(tab.supportsTextEditing)

        let imageTab = EditorTabModel(
            filePath: "assets/sample.png",
            displayName: "sample.png",
            fileKind: .image
        )
        #expect(try JSONDecoder().decode(EditorTabModel.self, from: JSONEncoder().encode(imageTab)) == imageTab)
        #expect(imageTab.isMediaOnly)
        #expect(!imageTab.supportsTextEditing)

        let svgTab = EditorTabModel(
            filePath: "assets/logo.svg",
            displayName: "logo.svg",
            fileKind: .svg
        )
        #expect(!svgTab.isMediaOnly)
        #expect(svgTab.supportsTextEditing)

        for kind in EditorFileKind.allCases {
            let t = EditorTabModel(filePath: "f", displayName: "f", fileKind: kind)
            let expectsEditable = (kind == .text || kind == .svg)
            #expect(t.supportsTextEditing == expectsEditable)
            #expect(t.isMediaOnly == !expectsEditable)
        }

        // Backward compatibility: decode JSON payload without `fileKind`
        let legacyID = UUID()
        let legacyJSON = """
        {
          "id": "\(legacyID.uuidString)",
          "filePath": "Sources/Legacy.swift",
          "displayName": "Legacy.swift",
          "isDirty": false,
          "cursorLine": 7
        }
        """
        let decodedLegacy = try JSONDecoder().decode(EditorTabModel.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.id == legacyID)
        #expect(decodedLegacy.fileKind == .text)
        #expect(decodedLegacy.supportsTextEditing)

        let match = WorkspaceSearchMatch(
            id: UUID(),
            filePath: "Sources/Main.swift",
            line: 12,
            preview: "let status = EntitlementStatus.lifetimeUnlocked"
        )
        #expect(try JSONDecoder().decode(WorkspaceSearchMatch.self, from: JSONEncoder().encode(match)) == match)
    }

    @Test("OrchestrationContracts Codable round-trips")
    func orchestrationContractsRoundTrip() throws {
        let now = Date(timeIntervalSince1970: 1_766_930_000)
        let startedAt = Date(timeIntervalSince1970: 1_766_929_700)
        let workspaceID = UUID()

        #expect(OrchestratedAgentStatus.allCases == [
            .queued, .running, .waitingPermission, .idle, .completed, .blocked, .failed, .cancelled,
        ])
        #expect(OrchestrationWorkerKind.allCases == [.chat, .terminal])
        #expect(OrchestrationSendMode.allCases == [.queue, .steer])

        let session = OrchestratedSessionSummary(
            id: UUID(),
            workspaceID: workspaceID,
            workspaceName: "feat-m4",
            branch: "feat/m4",
            agentPresetID: "omp-default",
            kind: .chat,
            status: .running,
            tags: ["ios", "orchestrator"],
            prompt: "Implement multi-agent governor",
            lastOutputSummary: "Updated contracts",
            queuePosition: nil,
            startedAt: startedAt,
            updatedAt: now
        )
        #expect(try JSONDecoder().decode(OrchestratedSessionSummary.self, from: JSONEncoder().encode(session)) == session)

        let queuedSession = OrchestratedSessionSummary(
            id: UUID(),
            workspaceID: workspaceID,
            workspaceName: "feat-m4-tests",
            branch: "feat/m4-tests",
            agentPresetID: "omp-reviewer",
            kind: .terminal,
            status: .queued,
            tags: ["tests"],
            prompt: "Run swift test",
            lastOutputSummary: "",
            queuePosition: 1,
            startedAt: nil,
            updatedAt: now
        )
        #expect(try JSONDecoder().decode(OrchestratedSessionSummary.self, from: JSONEncoder().encode(queuedSession)) == queuedSession)

        let snapshot = OrchestrationSnapshot(
            memoryTier: .high12PlusGB,
            maxHeavyWorkers: 5,
            activeHeavyWorkers: 2,
            queuedCount: 1,
            suspendedDevServerCount: 1,
            sessions: [session, queuedSession]
        )
        #expect(try JSONDecoder().decode(OrchestrationSnapshot.self, from: JSONEncoder().encode(snapshot)) == snapshot)

        let report = TelemetryMemoryReport(
            id: UUID(),
            timestamp: now,
            cumulativeMemoryResourceLimitExitCount: 0,
            peakMemoryUsageBytes: 2_147_483_648,
            averageSuspendedMemoryBytes: 67_108_864,
            source: "MetricKit"
        )
        #expect(try JSONDecoder().decode(TelemetryMemoryReport.self, from: JSONEncoder().encode(report)) == report)
    }

    @Test("LiveActivityContracts Codable round-trips")
    func liveActivityContractsRoundTrip() throws {
        let now = Date(timeIntervalSince1970: 1_766_930_000)
        #expect(AgentActivityPhase.allCases == [.queued, .running, .waitingPermission, .completed, .failed])

        let snapshot = AgentActivitySnapshot(
            runID: UUID(),
            workspaceName: "feat-m4",
            branchName: "feat/m4",
            phase: .waitingPermission,
            activeWorkerCount: 2,
            queuedWorkerCount: 1,
            statusSummary: "Approval needed for git push",
            pendingPermissionTitle: "Approve git push?",
            updatedAt: now
        )
        #expect(try JSONDecoder().decode(AgentActivitySnapshot.self, from: JSONEncoder().encode(snapshot)) == snapshot)

        #if canImport(ActivityKit) && os(iOS)
        let attributes = VibeArborAgentActivityAttributes(
            runID: snapshot.runID,
            workspaceName: snapshot.workspaceName,
            branchName: snapshot.branchName
        )
        let contentState = VibeArborAgentActivityAttributes.ContentState(
            phase: snapshot.phase,
            activeWorkerCount: snapshot.activeWorkerCount,
            queuedWorkerCount: snapshot.queuedWorkerCount,
            statusSummary: snapshot.statusSummary,
            pendingPermissionTitle: snapshot.pendingPermissionTitle,
            updatedAt: snapshot.updatedAt
        )
        #expect(attributes.runID == snapshot.runID)
        #expect(try JSONDecoder().decode(VibeArborAgentActivityAttributes.ContentState.self, from: JSONEncoder().encode(contentState)) == contentState)
        #endif
    }

    @Test("MultiSceneContracts Codable round-trips")
    func multiSceneContractsRoundTrip() throws {
        let now = Date(timeIntervalSince1970: 1_766_930_000)
        let workspaceID = UUID()

        #expect(SceneWindowRole.allCases == [.primaryIDE, .externalPreview, .workspaceWindow])
        #expect(SceneSyncEventKind.allCases == [.workspaceUpdated, .layoutUpdated, .agentSessionUpdated, .previewPortChanged])

        let payload = SceneWindowPayload(
            sceneID: "scene-external-1",
            workspaceID: workspaceID,
            workspacePath: "/worktrees/feat-m4",
            role: .externalPreview,
            initialPreviewURL: "http://127.0.0.1:3000"
        )
        #expect(try JSONDecoder().decode(SceneWindowPayload.self, from: JSONEncoder().encode(payload)) == payload)

        let event = SceneSyncEvent(
            originSceneID: "scene-primary",
            workspaceID: workspaceID,
            kind: .previewPortChanged,
            timestamp: now
        )
        #expect(try JSONDecoder().decode(SceneSyncEvent.self, from: JSONEncoder().encode(event)) == event)
    }

    @Test("DevRuntimeDTOs Codable round-trips and M8 XPC interfaces")
    func devRuntimeDTOsAndM8XPCInterfaces() throws {
        #expect(JSTransformMode.browserESM.rawValue == "browser_esm")
        #expect(JSTransformMode.workerCJS.rawValue == "worker_cjs")
        #expect(JSTransformMode.check.rawValue == "check")
        #expect(JSTransformMode.svgr.rawValue == "svgr")

        let transformOutput = JSTransformOutput(
            exitCode: 0,
            code: "export const x = 1;",
            sourceMap: #"{"version":3}"#,
            error: nil,
            exportsJSON: #"["x"]"#
        )
        #expect(try JSONDecoder().decode(JSTransformOutput.self, from: JSONEncoder().encode(transformOutput)) == transformOutput)

        let resolveOptions = JSResolveOptions(
            conditions: ["browser", "import"],
            mainFields: ["browser", "module", "main"],
            extensions: [".ts", ".tsx", ".js"],
            tsconfigPath: "/repo/tsconfig.json",
            aliases: ["@": "/repo/src"]
        )
        #expect(try JSONDecoder().decode(JSResolveOptions.self, from: JSONEncoder().encode(resolveOptions)) == resolveOptions)

        let prebundleOptions = PrebundleOptions(
            entryPoints: ["react", "react-dom/client"],
            projectRoot: "/repo",
            outDir: "/repo/node_modules/.vite/deps",
            aliases: ["@": "/repo/src"],
            defines: ["process.env.NODE_ENV": "\"development\""]
        )
        #expect(try JSONDecoder().decode(PrebundleOptions.self, from: JSONEncoder().encode(prebundleOptions)) == prebundleOptions)

        let prebundleReport = PrebundleReport(
            exitCode: 0,
            bundledFiles: ["react.js", "chunk-shared.js"],
            depHash: "abc123",
            metadataJSON: #"{"optimized":{}}"#,
            warnings: []
        )
        #expect(try JSONDecoder().decode(PrebundleReport.self, from: JSONEncoder().encode(prebundleReport)) == prebundleReport)

        let archiveResult = ArchiveExtractResult(
            status: "ok",
            reason: nil,
            blockedFiles: [],
            wasmFiles: ["pkg/wasm.wasm"],
            extractedFileCount: 12,
            extractedBytes: 4096
        )
        #expect(try JSONDecoder().decode(ArchiveExtractResult.self, from: JSONEncoder().encode(archiveResult)) == archiveResult)

        let devConfig = DevServerConfig(
            rootPath: "/repo/frontend",
            port: 5173,
            allowLAN: true,
            publicDir: "public",
            entryHTML: "index.html",
            workspaceRoots: ["/repo"],
            aliases: ["@": "/repo/frontend/src"],
            defines: ["__DEV__": "true"],
            proxyRules: [DevServerProxyRule(prefix: "/api", target: "http://127.0.0.1:8787")]
        )
        #expect(try JSONDecoder().decode(DevServerConfig.self, from: JSONEncoder().encode(devConfig)) == devConfig)

        let devStatus = DevServerStatus(
            running: true,
            port: 5173,
            allowLAN: true,
            rootPath: "/repo/frontend",
            urlString: "http://127.0.0.1:5173",
            lanURLString: "http://192.168.1.25:5173",
            lastError: nil,
            hmrClientCount: 2,
            updatedAtMs: 1_766_930_000_000
        )
        #expect(try JSONDecoder().decode(DevServerStatus.self, from: JSONEncoder().encode(devStatus)) == devStatus)

        let installSummary = InstallSummary(
            installedCount: 12,
            reusedFromCacheCount: 4,
            shimmedPackages: ["esbuild"],
            skippedOptionalPackages: ["fsevents"],
            skippedLifecycleScriptCount: 2,
            warnings: ["Skipped 2 lifecycle script(s)"],
            lockfilePath: "/repo/bun.lock"
        )
        #expect(try JSONDecoder().decode(InstallSummary.self, from: JSONEncoder().encode(installSummary)) == installSummary)

        let workerInterface = makeBunWorkerXPCInterface()
        let runWithIDSelector = #selector(BunWorkerXPCProtocol.runCommandWithID(commandID:argv:cwd:env:reply:))
        let runWithIDArgvClasses = workerInterface.classes(for: runWithIDSelector, argumentIndex: 1, ofReply: false)
        #expect(runWithIDArgvClasses.contains { ($0 as? AnyClass) === NSArray.self })
        #expect(runWithIDArgvClasses.contains { ($0 as? AnyClass) === NSString.self })
        let runWithIDEnvClasses = workerInterface.classes(for: runWithIDSelector, argumentIndex: 3, ofReply: false)
        #expect(runWithIDEnvClasses.contains { ($0 as? AnyClass) === NSDictionary.self })
        #expect(runWithIDEnvClasses.contains { ($0 as? AnyClass) === NSString.self })

        let notifySelector = #selector(BunWorkerXPCProtocol.notifyFilesChanged(paths:reply:))
        let notifyClasses = workerInterface.classes(for: notifySelector, argumentIndex: 0, ofReply: false)
        #expect(notifyClasses.contains { ($0 as? AnyClass) === NSArray.self })
        #expect(notifyClasses.contains { ($0 as? AnyClass) === NSString.self })

        let clientInterface = makeBunWorkerClientXPCInterface()
        #expect(protocol_isEqual(clientInterface.protocol, BunWorkerClientXPCProtocol.self))
        #expect(NSStringFromProtocol(clientInterface.protocol) == "VABunWorkerClientXPCProtocol")
    }

    @Test("OmpApprovalMode cases, CLI args, TUI launch parsing, flag extraction, and snapshot decoding")
    func ompApprovalModeContracts() throws {
        #expect(OmpApprovalMode.defaultMode == .write)
        #expect(OmpApprovalMode.alwaysAsk.rawValue == "always-ask")
        #expect(OmpApprovalMode.alwaysAskCached.rawValue == "always-ask-cached")
        #expect(OmpApprovalMode.write.rawValue == "write")
        #expect(OmpApprovalMode.yolo.rawValue == "yolo")
        #expect(OmpApprovalMode.allCases == [.alwaysAsk, .alwaysAskCached, .write, .yolo])

        #expect(OmpApprovalMode.alwaysAsk.launchCommandLine == "omp --approval-mode always-ask")
        #expect(OmpApprovalMode.alwaysAskCached.launchCommandLine == "omp --approval-mode always-ask-cached")
        #expect(OmpApprovalMode.write.launchCommandLine == "omp --approval-mode write")
        #expect(OmpApprovalMode.yolo.launchCommandLine == "omp --yolo")

        for mode in OmpApprovalMode.allCases {
            #expect(!mode.displayName.isEmpty)
            #expect(!mode.shortDescription.isEmpty)
            #expect(mode.id == mode.rawValue)
        }

        // TUI launch command parsing
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp") == .launch(approvalModeOverride: nil))
        #expect(OmpApprovalMode.parseTUILaunchCommand("  omp   tui ") == .launch(approvalModeOverride: nil))
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp --yolo") == .launch(approvalModeOverride: .yolo))
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp tui --yolo") == .launch(approvalModeOverride: .yolo))
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp --approval-mode always-ask") == .launch(approvalModeOverride: .alwaysAsk))
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp tui --approval-mode=always-ask-cached") == .launch(approvalModeOverride: .alwaysAskCached))
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp --yolo --approval-mode write") == .launch(approvalModeOverride: .write))
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp --approval-mode always-ask --yolo") == .launch(approvalModeOverride: .yolo))

        // Non-TUI commands and compound shell commands
        #expect(OmpApprovalMode.parseTUILaunchCommand("") == .notTUILaunch)
        #expect(OmpApprovalMode.parseTUILaunchCommand("ls -la") == .notTUILaunch)
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp status") == .notTUILaunch)
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp --help") == .notTUILaunch)
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp -v") == .notTUILaunch)
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp -p \"hello\"") == .notTUILaunch)
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp --yolo -p \"hello\"") == .notTUILaunch)
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp ask \"hello\"") == .notTUILaunch)
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp; ls") == .notTUILaunch)
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp && echo hi") == .notTUILaunch)
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp || echo fail") == .notTUILaunch)
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp | cat") == .notTUILaunch)
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp > out.txt") == .notTUILaunch)
        #expect(OmpApprovalMode.parseTUILaunchCommand("omp < in.txt") == .notTUILaunch)

        // Invalid usage
        if case let .invalidUsage(msg) = OmpApprovalMode.parseTUILaunchCommand("omp --approval-mode") {
            #expect(msg.contains("always-ask"))
            #expect(msg.contains("yolo"))
        } else {
            Issue.record("Expected .invalidUsage for missing --approval-mode value")
        }
        if case let .invalidUsage(msg) = OmpApprovalMode.parseTUILaunchCommand("omp tui --approval-mode=bogus") {
            #expect(msg.contains("bogus"))
            #expect(msg.contains("always-ask-cached"))
        } else {
            Issue.record("Expected .invalidUsage for invalid --approval-mode=bogus")
        }
        if case .invalidUsage = OmpApprovalMode.parseTUILaunchCommand("omp --unknown-flag") {} else {
            Issue.record("Expected .invalidUsage for unknown flag on omp")
        }
        if case .invalidUsage = OmpApprovalMode.parseTUILaunchCommand("omp tui extra") {} else {
            Issue.record("Expected .invalidUsage for extra arg on omp tui")
        }

        // extractApprovalModeFlags
        let extracted1 = try OmpApprovalMode.extractApprovalModeFlags(from: ["--yolo", "-p", "hi"]).get()
        #expect(extracted1.modeOverride == .yolo)
        #expect(extracted1.remainingArgs == ["-p", "hi"])

        let extracted2 = try OmpApprovalMode.extractApprovalModeFlags(from: ["ask", "--approval-mode", "always-ask", "hi"]).get()
        #expect(extracted2.modeOverride == .alwaysAsk)
        #expect(extracted2.remainingArgs == ["ask", "hi"])

        let extracted3 = try OmpApprovalMode.extractApprovalModeFlags(from: ["--yolo", "--approval-mode=always-ask-cached", "status"]).get()
        #expect(extracted3.modeOverride == .alwaysAskCached)
        #expect(extracted3.remainingArgs == ["status"])

        let extractedEmpty = try OmpApprovalMode.extractApprovalModeFlags(from: ["status"]).get()
        #expect(extractedEmpty.modeOverride == nil)
        #expect(extractedEmpty.remainingArgs == ["status"])

        if case let .failure(err) = OmpApprovalMode.extractApprovalModeFlags(from: ["-p", "--approval-mode"]) {
            #expect(err.message.contains("always-ask"))
        } else {
            Issue.record("Expected failure for missing --approval-mode argument")
        }
        if case let .failure(err) = OmpApprovalMode.extractApprovalModeFlags(from: ["--approval-mode=nope"]) {
            #expect(err.message.contains("nope"))
        } else {
            Issue.record("Expected failure for invalid --approval-mode value")
        }

        // Backward-compatible decoding when approvalMode is absent from JSON
        let legacyJSON = Data("""
        {
          "modelRoles": [],
          "enabledModels": [],
          "modelProviderOrder": [],
          "modelOverrides": [],
          "agents": [],
          "skills": [],
          "prompts": [],
          "appearance": {
            "statuslinePreset": "pastelOpenRouter",
            "darkTheme": "titanium",
            "lightTheme": "light",
            "symbolPreset": "nerd",
            "hideThinkingBlock": false
          },
          "approvalRules": []
        }
        """.utf8)
        let decodedLegacy = try JSONDecoder().decode(OmpConfigurationSnapshot.self, from: legacyJSON)
        #expect(decodedLegacy.approvalMode == .write)

        var customSnapshot = OmpConfigurationSnapshot(approvalMode: .yolo)
        let encoded = try JSONEncoder().encode(customSnapshot)
        let decodedCustom = try JSONDecoder().decode(OmpConfigurationSnapshot.self, from: encoded)
        #expect(decodedCustom.approvalMode == .yolo)
        customSnapshot.approvalMode = .alwaysAskCached
        #expect(customSnapshot.approvalMode == .alwaysAskCached)
    }
}
