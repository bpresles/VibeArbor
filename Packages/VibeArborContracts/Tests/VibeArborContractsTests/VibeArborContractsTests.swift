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
}
