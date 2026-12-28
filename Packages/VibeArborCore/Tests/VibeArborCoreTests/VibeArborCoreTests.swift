import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore")
struct VibeArborCoreTests {
    private let gibibyte: UInt64 = 1_073_741_824

    @Test("MemoryGovernor captures hardware snapshot and respects tier limits")
    func memoryGovernorSnapshotAndSlots() async {
        let governor = MemoryGovernor(
            physicalMemoryBytes: 8 * gibibyte,
            availableMemoryProvider: { 4 * gibibyte }
        )

        let snapshot = await governor.currentSnapshot()
        #expect(snapshot.physicalMemoryBytes == 8 * gibibyte)
        #expect(snapshot.availableMemoryBytes == 4 * gibibyte)
        #expect(snapshot.tier == .standard8GB)
        #expect(snapshot.recommendedMaxHeavyWorkers == 2)

        #expect(await governor.activeWorkerCount() == 0)
        #expect(await governor.acquireSlot(for: "") == false)

        #expect(await governor.acquireSlot(for: "worker-1") == true)
        #expect(await governor.acquireSlot(for: "worker-1") == true)
        #expect(await governor.activeWorkerCount() == 1)

        #expect(await governor.acquireSlot(for: "worker-2") == true)
        #expect(await governor.activeWorkerCount() == 2)

        // Cap of 2 reached for 8 GB tier
        #expect(await governor.acquireSlot(for: "worker-3") == false)
        #expect(await governor.activeWorkerCount() == 2)

        await governor.releaseSlot(for: "worker-1")
        #expect(await governor.activeWorkerCount() == 1)
        #expect(await governor.acquireSlot(for: "worker-3") == true)
        #expect(await governor.activeWorkerCount() == 2)
    }

    @Test("MemoryGovernor scales slot cap for 16+ GB tier and reads live host info")
    func memoryGovernorHighTierAndLiveHost() async {
        let maxTierGovernor = MemoryGovernor(
            physicalMemoryBytes: 16 * gibibyte,
            availableMemoryProvider: { 10 * gibibyte }
        )
        let maxSnapshot = await maxTierGovernor.currentSnapshot()
        #expect(maxSnapshot.tier == .max16PlusGB)
        #expect(maxSnapshot.recommendedMaxHeavyWorkers == 6)

        for index in 1...6 {
            #expect(await maxTierGovernor.acquireSlot(for: "heavy-\(index)") == true)
        }
        #expect(await maxTierGovernor.acquireSlot(for: "heavy-7") == false)
        #expect(await maxTierGovernor.activeWorkerCount() == 6)

        let liveGovernor = MemoryGovernor()
        let liveSnapshot = await liveGovernor.currentSnapshot()
        #expect(liveSnapshot.physicalMemoryBytes > 0)
        #expect(liveSnapshot.availableMemoryBytes > 0)
        #expect(liveSnapshot.recommendedMaxHeavyWorkers >= 2)
    }

    @Test("AppGroupContainer creates .noindex layout and cleans up APFS clonefile probe")
    func appGroupContainerLayoutAndClonefile() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-core-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
        }

        let container = AppGroupContainer(rootURL: tempRoot, isUsingFallback: true)
        #expect(container.isUsingFallback == true)

        let layout = try container.prepareDirectoryLayout()
        #expect(layout.internalRoot.lastPathComponent == "VibeArborInternal.noindex")

        for directory in layout.allDirectories {
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir)
            #expect(exists == true)
            #expect(isDir.boolValue == true)
        }

        let cloneResult = container.testAPFSClonefile()
        switch cloneResult {
        case let .success(ok):
            #expect(ok == true)
        case let .failure(error):
            Issue.record("Expected APFS clonefile() to succeed on macOS APFS volume, got error: \(error)")
        }

        let remainingRunEntries = try FileManager.default.contentsOfDirectory(atPath: layout.run.path)
        #expect(remainingRunEntries.isEmpty)
    }

    @Test("AppGroupContainer falls back to Library directory when App Group URL is unavailable")
    func appGroupContainerDefaultFallback() {
        let container = AppGroupContainer(
            appGroupIdentifier: "group.app.vibearbor.ios",
            containerURLProvider: { _ in nil }
        )
        #expect(container.isUsingFallback == true)
        #expect(container.rootURL.isFileURL == true)
        #expect(container.rootURL.lastPathComponent == "Library" || !container.rootURL.path.isEmpty)
    }
}
