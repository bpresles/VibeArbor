import Dispatch
import Foundation
import JavaScriptCore
import VibeArborContracts

/// Bounded parallel worker pool executing test files across distinct `JSVirtualMachine` + `JSSession` instances.
public enum TestWorkerPool {
    private static let lowAvailableMemoryThresholdBytes: UInt64 = 1_288_490_188 // 1.2 GiB
    private static let vmRecycleIntervalFiles = 20

    /// Computes the safe worker concurrency bounded by device memory tier, available memory headroom,
    /// CPU core count, and user flags (`--runInBand`, `--maxWorkers`, `--no-file-parallelism`).
    public static func recommendedWorkerCount(
        fileCount: Int,
        requestedMaxWorkers: Int?,
        runInBand: Bool,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
        availableMemoryBytes: UInt64? = nil,
        activeCores: Int = ProcessInfo.processInfo.activeProcessorCount
    ) -> Int {
        guard fileCount > 0 else { return 1 }
        if runInBand || fileCount == 1 {
            return 1
        }

        let effectiveAvailable: UInt64 = availableMemoryBytes ?? readAvailableMemory(fallbackPhysical: physicalMemoryBytes)
        if effectiveAvailable < lowAvailableMemoryThresholdBytes {
            return 1
        }

        let tier = MemoryTier.classify(physicalMemoryBytes: physicalMemoryBytes)
        let tierCap: Int
        switch tier {
        case .standard8GB:
            tierCap = 2
        case .high12PlusGB:
            tierCap = max(1, min(activeCores - 1, 3))
        case .max16PlusGB:
            tierCap = max(1, min(activeCores - 1, 4))
        }

        var workers = min(tierCap, fileCount)
        if let requestedMaxWorkers, requestedMaxWorkers > 0 {
            workers = min(workers, requestedMaxWorkers)
        }
        return max(1, workers)
    }

    private static func readAvailableMemory(fallbackPhysical: UInt64) -> UInt64 {
        #if os(iOS) && canImport(os)
        return UInt64(os_proc_available_memory())
        #else
        return fallbackPhysical
        #endif
    }

    /// Executes `files` across `workerCount` parallel worker slots, returning reports in original `files` order.
    public static func execute(
        files: [String],
        workerCount: Int,
        bail: Bool,
        cancelCheck: (@Sendable () -> Bool)?,
        onFileCompleted: (@Sendable (TestFileReport) -> Void)? = nil,
        runFile: @escaping @Sendable (_ filePath: String, _ workerIndex: Int, _ virtualMachine: JSVirtualMachine) -> TestFileReport
    ) -> (reports: [TestFileReport], cancelled: Bool) {
        guard !files.isEmpty else {
            return ([], false)
        }

        let effectiveWorkers = max(1, min(workerCount, files.count))

        if effectiveWorkers == 1 {
            var vm: JSVirtualMachine? = JSVirtualMachine()!
            defer {
                JSSession.vmTeardownLock.withLock {
                    vm = nil
                }
            }
            var reports: [TestFileReport] = []
            reports.reserveCapacity(files.count)
            var handled = 0
            for file in files {
                if cancelCheck?() == true {
                    return (reports, true)
                }
                if bail && reports.contains(where: { $0.failCount > 0 || $0.fileError != nil }) {
                    break
                }
                if handled > 0 && handled % vmRecycleIntervalFiles == 0 {
                    JSSession.vmTeardownLock.withLock {
                        vm = nil
                    }
                    vm = JSVirtualMachine()!
                }
                guard let activeVM = vm else { break }
                let report = autoreleasepool {
                    runFile(file, 0, activeVM)
                }
                reports.append(report)
                onFileCompleted?(report)
                handled += 1
            }
            return (reports, false)
        }

        final class SharedCoordinator: @unchecked Sendable {
            private let lock = NSLock()
            private let files: [String]
            private let bail: Bool
            private var nextIndex = 0
            private var bailTriggered = false
            private var cancelled = false
            private var results: [TestFileReport?]

            init(files: [String], bail: Bool) {
                self.files = files
                self.bail = bail
                self.results = Array(repeating: nil, count: files.count)
            }

            func nextJob(cancelCheck: (@Sendable () -> Bool)?) -> (index: Int, file: String)? {
                if cancelCheck?() == true {
                    lock.withLock { cancelled = true }
                    return nil
                }
                return lock.withLock {
                    if cancelled || (bail && bailTriggered) || nextIndex >= files.count {
                        return nil
                    }
                    let idx = nextIndex
                    nextIndex += 1
                    return (idx, files[idx])
                }
            }

            func record(index: Int, report: TestFileReport) {
                lock.withLock {
                    results[index] = report
                    if bail && (report.failCount > 0 || report.fileError != nil) {
                        bailTriggered = true
                    }
                }
            }

            func markCancelled() {
                lock.withLock { cancelled = true }
            }

            func finish() -> (reports: [TestFileReport], cancelled: Bool) {
                lock.withLock {
                    (results.compactMap { $0 }, cancelled)
                }
            }
        }

        let coordinator = SharedCoordinator(files: files, bail: bail)
        let streamLock = NSLock()
        let group = DispatchGroup()

        for workerIndex in 0..<effectiveWorkers {
            group.enter()
            let queue = DispatchQueue(
                label: "app.vibearbor.test-worker.\(workerIndex)",
                qos: .userInitiated
            )
            queue.async {
                defer { group.leave() }
                var vm: JSVirtualMachine? = JSVirtualMachine()!
                var handledInVM = 0

                while let job = coordinator.nextJob(cancelCheck: cancelCheck) {
                    if cancelCheck?() == true {
                        coordinator.markCancelled()
                        break
                    }
                    if handledInVM > 0 && handledInVM % vmRecycleIntervalFiles == 0 {
                        JSSession.vmTeardownLock.withLock {
                            vm = nil
                        }
                        vm = JSVirtualMachine()!
                    }
                    guard let activeVM = vm else { break }
                    let report = autoreleasepool {
                        runFile(job.file, workerIndex, activeVM)
                    }
                    coordinator.record(index: job.index, report: report)
                    if let onFileCompleted {
                        streamLock.withLock {
                            onFileCompleted(report)
                        }
                    }
                    handledInVM += 1
                }
                JSSession.vmTeardownLock.withLock {
                    vm = nil
                }
            }
        }

        group.wait()
        return coordinator.finish()
    }
}
