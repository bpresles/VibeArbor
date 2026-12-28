import Foundation
import VibeArborContracts

#if os(iOS) && canImport(os)
import os
#endif

/// Tracks device memory tier, Jetsam headroom, concurrent heavy worker slot allocations,
/// FIFO waiter queues, and idle dev-server suspension.
public actor MemoryGovernor {
    private struct Waiter {
        let id: UUID
        let workerID: String
        let continuation: CheckedContinuation<Bool, Error>
    }

    private struct DevServerState {
        let id: String
        let port: UInt16
        var lastActivity: Date
        var isSuspended: Bool
    }

    private let physicalMemoryBytes: UInt64
    private let availableMemoryProvider: @Sendable () -> UInt64
    private var activeHeavyWorkerIDs: Set<String> = []
    private var waiters: [Waiter] = []
    private var devServers: [String: DevServerState] = [:]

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

    /// Acquires a heavy worker slot for `workerID`, suspending in FIFO order when at capacity.
    public func acquireSlotOrWait(for workerID: String) async throws -> Bool {
        guard !workerID.isEmpty else {
            return false
        }
        try Task.checkCancellation()
        if activeHeavyWorkerIDs.contains(workerID) {
            return true
        }
        if activeHeavyWorkerIDs.count < maxHeavyWorkers {
            activeHeavyWorkerIDs.insert(workerID)
            return true
        }

        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if activeHeavyWorkerIDs.contains(workerID) {
                    continuation.resume(returning: true)
                    return
                }
                if activeHeavyWorkerIDs.count < maxHeavyWorkers {
                    activeHeavyWorkerIDs.insert(workerID)
                    continuation.resume(returning: true)
                    return
                }
                waiters.append(Waiter(id: waiterID, workerID: workerID, continuation: continuation))
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(id: waiterID)
            }
        }
    }

    /// Releases any heavy worker slot held by `workerID` and promotes queued FIFO waiters while capacity allows.
    public func releaseSlot(for workerID: String) {
        activeHeavyWorkerIDs.remove(workerID)
        promoteWaitersIfAvailable()
    }

    /// Returns the number of currently active heavy worker slots.
    public func activeWorkerCount() -> Int {
        activeHeavyWorkerIDs.count
    }

    /// Returns the sorted list of currently active heavy worker IDs.
    public func activeWorkerIDs() -> [String] {
        activeHeavyWorkerIDs.sorted()
    }

    /// Returns the number of workers currently waiting in the FIFO queue.
    public func queuedWorkerCount() -> Int {
        waiters.count
    }

    /// Returns the 1-indexed FIFO queue position for `workerID`, or `nil` if not queued.
    public func queuePosition(for workerID: String) -> Int? {
        waiters.firstIndex(where: { $0.workerID == workerID }).map { $0 + 1 }
    }

    /// Returns `true` when reported available memory falls below `minimumHeadroomBytes`.
    public func isUnderMemoryPressure(minimumHeadroomBytes: UInt64 = 512 * 1024 * 1024) -> Bool {
        availableMemoryProvider() < minimumHeadroomBytes
    }

    // MARK: - Idle Dev-Server Tracking

    /// Registers (or refreshes) a dev server for idle suspension tracking.
    public func registerDevServer(id: String, port: UInt16, now: Date = Date()) {
        guard !id.isEmpty else {
            return
        }
        devServers[id] = DevServerState(id: id, port: port, lastActivity: now, isSuspended: false)
    }

    /// Updates the last-activity timestamp for a tracked dev server and clears suspended state if active.
    public func touchDevServerActivity(id: String, now: Date = Date()) {
        guard var existing = devServers[id] else {
            return
        }
        existing.lastActivity = now
        existing.isSuspended = false
        devServers[id] = existing
    }

    /// Removes a dev server from idle tracking.
    public func unregisterDevServer(id: String) {
        devServers.removeValue(forKey: id)
    }

    /// Marks active dev servers whose idle duration meets `idleThresholdSeconds` as suspended
    /// and releases their heavy worker slots, returning the newly suspended IDs.
    public func suspendIdleDevServers(idleThresholdSeconds: TimeInterval, now: Date = Date()) -> [String] {
        var newlySuspended: [String] = []
        for id in devServers.keys.sorted() {
            guard var server = devServers[id], !server.isSuspended else {
                continue
            }
            if now.timeIntervalSince(server.lastActivity) >= idleThresholdSeconds {
                server.isSuspended = true
                devServers[id] = server
                releaseSlot(for: id)
                newlySuspended.append(id)
            }
        }
        return newlySuspended
    }

    /// Returns the number of currently suspended dev servers.
    public func suspendedDevServerCount() -> Int {
        devServers.values.filter(\.isSuspended).count
    }

    /// Returns `true` if `id` is tracked and currently suspended.
    public func isDevServerSuspended(id: String) -> Bool {
        devServers[id]?.isSuspended ?? false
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

    // MARK: - Private Helpers

    private func cancelWaiter(id waiterID: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else {
            return
        }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func promoteWaitersIfAvailable() {
        var index = 0
        while index < waiters.count {
            let workerID = waiters[index].workerID
            if activeHeavyWorkerIDs.contains(workerID) {
                // Coalesce duplicate concurrent waiters once the worker already holds an active slot.
                let waiter = waiters.remove(at: index)
                waiter.continuation.resume(returning: true)
                continue
            }
            if activeHeavyWorkerIDs.count < maxHeavyWorkers {
                let waiter = waiters.remove(at: index)
                activeHeavyWorkerIDs.insert(workerID)
                waiter.continuation.resume(returning: true)
                continue
            }
            index += 1
        }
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
