import Foundation
import VibeArborContracts

/// Actor-isolated store retaining the most recent MetricKit and manual memory telemetry reports.
public actor MetricKitTelemetryStore {
    public static let maxStoredReports = 50

    private var reports: [TelemetryMemoryReport] = []

    public init() {}

    /// Records a telemetry memory report, retaining at most the 50 most recent entries.
    public func record(_ report: TelemetryMemoryReport) {
        reports.append(report)
        if reports.count > Self.maxStoredReports {
            reports.removeFirst(reports.count - Self.maxStoredReports)
        }
    }

    /// Creates and records a manual or synthetic memory telemetry report.
    @discardableResult
    public func recordManualReport(
        cumulativeMemoryResourceLimitExitCount: Int,
        peakMemoryUsageBytes: UInt64,
        averageSuspendedMemoryBytes: UInt64,
        source: String = "manual",
        timestamp: Date = Date()
    ) -> TelemetryMemoryReport {
        let report = TelemetryMemoryReport(
            timestamp: timestamp,
            cumulativeMemoryResourceLimitExitCount: cumulativeMemoryResourceLimitExitCount,
            peakMemoryUsageBytes: peakMemoryUsageBytes,
            averageSuspendedMemoryBytes: averageSuspendedMemoryBytes,
            source: source
        )
        record(report)
        return report
    }

    /// Returns all retained reports in chronological order (up to 50).
    public func allReports() -> [TelemetryMemoryReport] {
        reports
    }

    /// Returns the most recently recorded telemetry report, if any.
    public func latestReport() -> TelemetryMemoryReport? {
        reports.last
    }

    /// Sums the recorded Jetsam (memory resource limit) exit counts across retained reports.
    public func totalJetsamExits() -> Int {
        reports.reduce(0) { partialResult, report in
            partialResult + max(0, report.cumulativeMemoryResourceLimitExitCount)
        }
    }
}

#if canImport(MetricKit) && os(iOS)
import MetricKit

/// Subscribes to iOS `MXMetricManager` payloads and forwards memory/Jetsam telemetry to `MetricKitTelemetryStore`.
public final class MetricKitTelemetryObserver: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    private let store: MetricKitTelemetryStore
    private let lock = NSLock()
    private var isSubscribed = false

    public init(store: MetricKitTelemetryStore) {
        self.store = store
        super.init()
    }

    deinit {
        stopObserving()
    }

    /// Registers this observer with `MXMetricManager.shared`.
    public func startObserving() {
        lock.lock()
        defer { lock.unlock() }
        guard !isSubscribed else {
            return
        }
        MXMetricManager.shared.add(self)
        isSubscribed = true
    }

    /// Unregisters this observer from `MXMetricManager.shared`.
    public func stopObserving() {
        lock.lock()
        defer { lock.unlock() }
        guard isSubscribed else {
            return
        }
        MXMetricManager.shared.remove(self)
        isSubscribed = false
    }

    public func didReceive(_ payloads: [MXMetricPayload]) {
        let extractedReports: [TelemetryMemoryReport] = payloads.map { payload in
            let jetsamExits = payload.applicationExitMetrics?
                .backgroundExitData
                .cumulativeMemoryResourceLimitExitCount ?? 0
            let peakBytesRaw = payload.memoryMetrics?.peakMemoryUsage.converted(to: .bytes).value ?? 0
            let peakMemoryBytes = Self.safeByteCount(from: peakBytesRaw)
            let averageSuspendedRaw = payload.memoryMetrics?.averageSuspendedMemory.averageMeasurement.converted(to: .bytes).value ?? 0
            let averageSuspendedBytes = Self.safeByteCount(from: averageSuspendedRaw)
            return TelemetryMemoryReport(
                timestamp: payload.timeStampEnd,
                cumulativeMemoryResourceLimitExitCount: jetsamExits,
                peakMemoryUsageBytes: peakMemoryBytes,
                averageSuspendedMemoryBytes: averageSuspendedBytes,
                source: "metrickit"
            )
        }

        Task { [store] in
            for report in extractedReports {
                await store.record(report)
            }
        }
    }

    private static func safeByteCount(from bytes: Double) -> UInt64 {
        guard bytes.isFinite, bytes > 0 else {
            return 0
        }
        if bytes >= Double(UInt64.max) {
            return UInt64.max
        }
        return UInt64(bytes)
    }
}
#endif
