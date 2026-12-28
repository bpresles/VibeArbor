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
}
