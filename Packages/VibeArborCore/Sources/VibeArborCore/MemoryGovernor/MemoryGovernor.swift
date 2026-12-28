import Foundation
import VibeArborContracts

#if os(iOS) && canImport(os)
import os
#endif

/// Tracks device memory tier, Jetsam headroom, and concurrent heavy worker slot allocations.
public actor MemoryGovernor {
    private let physicalMemoryBytes: UInt64
    private let availableMemoryProvider: @Sendable () -> UInt64
    private var activeHeavyWorkerIDs: Set<String> = []

    /// Hardware tier classified from total device physical memory.
    public nonisolated let tier: MemoryTier

    /// Maximum concurrent heavy out-of-process workers allowed for `tier`.
    public nonisolated let maxHeavyWorkers: Int

    public init() {
        let physical = ProcessInfo.processInfo.physicalMemory
        self.physicalMemoryBytes = physical
        self.tier = MemoryTier.classify(physicalMemoryBytes: physical)
        self.maxHeavyWorkers = self.tier.recommendedMaxHeavyWorkers
        self.availableMemoryProvider = {
            Self.readSystemAvailableMemory(fallbackPhysicalMemoryBytes: physical)
        }
    }

    /// Designated initializer allowing deterministic memory overrides in tests.
    public init(
        physicalMemoryBytes: UInt64,
        availableMemoryProvider: (@Sendable () -> UInt64)? = nil
    ) {
        self.physicalMemoryBytes = physicalMemoryBytes
        self.tier = MemoryTier.classify(physicalMemoryBytes: physicalMemoryBytes)
        self.maxHeavyWorkers = self.tier.recommendedMaxHeavyWorkers
        self.availableMemoryProvider = availableMemoryProvider ?? {
            Self.readSystemAvailableMemory(fallbackPhysicalMemoryBytes: physicalMemoryBytes)
        }
    }

    /// Attempts to reserve a heavy worker slot for `workerID`.
    /// Returns `true` if the worker already holds a slot or a new slot was granted.
    public func acquireSlot(for workerID: String) -> Bool {
        guard !workerID.isEmpty else {
            return false
        }
        if activeHeavyWorkerIDs.contains(workerID) {
            return true
        }
        guard activeHeavyWorkerIDs.count < maxHeavyWorkers else {
            return false
        }
        activeHeavyWorkerIDs.insert(workerID)
        return true
    }

    /// Releases any heavy worker slot held by `workerID`.
    public func releaseSlot(for workerID: String) {
        activeHeavyWorkerIDs.remove(workerID)
    }

    /// Returns the number of currently active heavy worker slots.
    public func activeWorkerCount() -> Int {
        activeHeavyWorkerIDs.count
    }

    /// Captures a point-in-time memory snapshot for telemetry and Jetsam awareness.
    public func currentSnapshot() -> MemorySnapshot {
        MemorySnapshot(
            physicalMemoryBytes: physicalMemoryBytes,
            availableMemoryBytes: availableMemoryProvider(),
            tier: tier,
            recommendedMaxHeavyWorkers: maxHeavyWorkers
        )
    }

    private static func readSystemAvailableMemory(fallbackPhysicalMemoryBytes: UInt64) -> UInt64 {
        #if os(iOS) && canImport(os)
        return UInt64(os_proc_available_memory())
        #else
        // `os_proc_available_memory()` is API_UNAVAILABLE on macOS; fall back to physical RAM on host tests.
        return fallbackPhysicalMemoryBytes
        #endif
    }
}
