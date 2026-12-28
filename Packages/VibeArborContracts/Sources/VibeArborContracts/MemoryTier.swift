import Foundation

/// Hardware memory tier of the host iPad, used by `MemoryGovernor` to cap concurrent heavy workers.
public enum MemoryTier: String, Codable, Sendable, CaseIterable {
    case standard8GB
    case high12PlusGB
    case max16PlusGB

    private static let gibibyte: UInt64 = 1_073_741_824

    /// Default concurrency limit for heavy out-of-process workers (`omp`, `bun`, dev servers).
    public var recommendedMaxHeavyWorkers: Int {
        switch self {
        case .standard8GB:
            return 2
        case .high12PlusGB:
            return 5
        case .max16PlusGB:
            return 6
        }
    }

    /// Classifies a device memory tier from total physical memory in bytes,
    /// using slightly lowered thresholds to tolerate iPadOS kernel/GPU carveouts.
    public static func classify(physicalMemoryBytes: UInt64) -> MemoryTier {
        if physicalMemoryBytes >= 14 * gibibyte {
            return .max16PlusGB
        }
        if physicalMemoryBytes >= 10 * gibibyte {
            return .high12PlusGB
        }
        return .standard8GB
    }
}

/// Point-in-time memory telemetry snapshot reported by a host or worker process.
public struct MemorySnapshot: Codable, Sendable, Equatable {
    public let physicalMemoryBytes: UInt64
    public let availableMemoryBytes: UInt64
    public let tier: MemoryTier
    public let recommendedMaxHeavyWorkers: Int
    public let timestamp: Date

    public init(
        physicalMemoryBytes: UInt64,
        availableMemoryBytes: UInt64,
        tier: MemoryTier,
        recommendedMaxHeavyWorkers: Int,
        timestamp: Date = Date()
    ) {
        self.physicalMemoryBytes = physicalMemoryBytes
        self.availableMemoryBytes = availableMemoryBytes
        self.tier = tier
        self.recommendedMaxHeavyWorkers = recommendedMaxHeavyWorkers
        self.timestamp = timestamp
    }

    public init(
        physicalMemoryBytes: UInt64,
        availableMemoryBytes: UInt64,
        timestamp: Date = Date()
    ) {
        let tier = MemoryTier.classify(physicalMemoryBytes: physicalMemoryBytes)
        self.init(
            physicalMemoryBytes: physicalMemoryBytes,
            availableMemoryBytes: availableMemoryBytes,
            tier: tier,
            recommendedMaxHeavyWorkers: tier.recommendedMaxHeavyWorkers,
            timestamp: timestamp
        )
    }
}
