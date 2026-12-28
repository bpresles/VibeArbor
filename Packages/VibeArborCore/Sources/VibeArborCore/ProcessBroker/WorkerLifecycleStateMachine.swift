import Foundation

/// Shared lifecycle state for out-of-process `ExtensionFoundation` worker hosts (`BunWorkerHost`, `GitWorkerHost`).
public enum WorkerLifecycleState: Sendable, Equatable {
    case idle
    case discovering
    case noExtensionFound(String)
    case connecting
    case running(runtimeVersion: String, workerPID: Int32, availableMemoryBytes: UInt64)
    case terminated(exitDetected: Bool, message: String)
    case failed(String)
}

/// Pure Swift generation-guard and slot-tracking state machine for out-of-process workers.
/// Compiled on both macOS and iOS so generation races and slot leaks are unit-tested natively.
public struct WorkerLifecycleStateMachine: Sendable, Equatable {
    public private(set) var state: WorkerLifecycleState = .idle
    public private(set) var currentGeneration: UInt64 = 0
    public private(set) var terminatedGeneration: UInt64 = 0
    public private(set) var activeSlotID: String?
    public private(set) var awaitingIntentionalExit: Bool = false

    public init() {}

    /// Advances generation for a new spawn attempt, returning the previous slot ID if one was still held.
    public mutating func prepareForSpawn() -> (generation: UInt64, previousSlotID: String?) {
        let previousSlot = activeSlotID
        activeSlotID = nil
        state = .connecting
        awaitingIntentionalExit = false
        currentGeneration &+= 1
        return (currentGeneration, previousSlot)
    }

    /// Associates a `MemoryGovernor` slot with the active generation.
    /// Returns `false` if the generation already became stale before slot attachment.
    public mutating func attachSlot(_ slotID: String, for generation: UInt64) -> Bool {
        guard isActive(generation: generation) else {
            return false
        }
        activeSlotID = slotID
        return true
    }

    /// Returns `true` only if `generation` is the latest active generation and has not terminated.
    public func isActive(generation: UInt64) -> Bool {
        generation == currentGeneration && terminatedGeneration != generation
    }

    public mutating func setState(_ newState: WorkerLifecycleState) {
        state = newState
    }

    /// Marks the active generation as expecting an intentional `exit(code)` (DEBUG isolation test).
    public mutating func markAwaitingIntentionalExit() {
        awaitingIntentionalExit = true
    }

    /// Records a successful ping/running transition only if `generation` is still active.
    @discardableResult
    public mutating func markRunning(
        generation: UInt64,
        runtimeVersion: String,
        workerPID: Int32,
        availableMemoryBytes: UInt64
    ) -> Bool {
        guard isActive(generation: generation) else {
            return false
        }
        state = .running(
            runtimeVersion: runtimeVersion,
            workerPID: workerPID,
            availableMemoryBytes: availableMemoryBytes
        )
        return true
    }

    /// Records a failure state only if `generation` is still active.
    @discardableResult
    public mutating func markFailed(generation: UInt64, message: String) -> Bool {
        guard isActive(generation: generation) else {
            return false
        }
        state = .failed(message)
        return true
    }

    /// Idempotently handles termination for `generation`. Returns `nil` if `generation` is stale or already terminated.
    public mutating func markTerminated(
        generation: UInt64,
        source: String
    ) -> (message: String, releasedSlotID: String?)? {
        guard isActive(generation: generation) else {
            return nil
        }
        terminatedGeneration = generation
        let wasIntentional = awaitingIntentionalExit
        awaitingIntentionalExit = false

        let releasedSlot = activeSlotID
        activeSlotID = nil

        let message = wasIntentional
            ? "Isolated worker exit detected via \(source); host app survived intact."
            : "Worker process interrupted unexpectedly via \(source)."
        state = .terminated(exitDetected: true, message: message)
        return (message, releasedSlot)
    }

    /// Advances generation so in-flight async calls from prior workers are ignored, returning any slot to release.
    public mutating func beginTeardown() -> String? {
        currentGeneration &+= 1
        terminatedGeneration = currentGeneration
        awaitingIntentionalExit = false
        let released = activeSlotID
        activeSlotID = nil
        return released
    }

    /// Clears `activeSlotID` if it matches `slotID`.
    public mutating func clearSlotIfMatching(_ slotID: String) {
        if activeSlotID == slotID {
            activeSlotID = nil
        }
    }
}
