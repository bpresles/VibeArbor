import Testing

/// Async FIFO concurrency gate for JavaScriptCore-heavy test suites.
///
/// Running multiple JSC `JSVirtualMachine` lifecycles concurrently across
/// Swift Testing's parallel test workers can trigger JavaScriptCore's
/// concurrent-GC `JSC::Heap::lastChanceToFinalize()` ParkingLot deadlock during
/// `VM::~VM()`. Using an actor + `CheckedContinuation` bounds active JS test
/// execution without blocking any cooperative thread-pool OS thread.
actor JSRuntimeAsyncGate {
    static let shared = JSRuntimeAsyncGate(maxConcurrent: 1)

    private let maxConcurrent: Int
    private var active: Int = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(maxConcurrent: Int) {
        self.maxConcurrent = maxConcurrent
    }

    func withPermit<T: Sendable>(
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async {
        if active < maxConcurrent {
            active += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else {
            active = max(0, active - 1)
        }
    }
}

struct JSRuntimeGateTrait: SuiteTrait, TestTrait, TestScoping {
    @TaskLocal private static var isHeld = false
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        // Acquire a permit only per concrete test case execution so a suite
        // holding a parent scope never deadlocks against its own child tests,
        // and guard nested scopes with a @TaskLocal re-entrancy flag.
        guard testCase != nil, !Self.isHeld else {
            try await function()
            return
        }
        try await JSRuntimeAsyncGate.shared.withPermit {
            try await Self.$isHeld.withValue(true) {
                try await function()
            }
        }
    }
}

extension Trait where Self == JSRuntimeGateTrait {
    static var jsRuntimeGate: Self { Self() }
}
