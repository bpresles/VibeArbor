import CryptoKit
import Foundation

// MARK: - Null-Preserving Codable Wrapper

/// Property wrapper that encodes `nil` as JSON `null` instead of omitting the key,
/// matching JavaScript/TypeScript objects where `=== null` checks are used.
@propertyWrapper
public struct NullEncodable<T: Codable & Sendable>: Codable, Sendable, Equatable where T: Equatable {
    public var wrappedValue: T?

    public init(wrappedValue: T?) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self.wrappedValue = nil
        } else {
            self.wrappedValue = try container.decode(T.self)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        if let value = wrappedValue {
            try container.encode(value)
        } else {
            try container.encodeNil()
        }
    }
}

// MARK: - Public API Response Models

public struct OmpStatsAggregated: Codable, Sendable, Equatable {
    public let totalRequests: Int
    public let successfulRequests: Int
    public let failedRequests: Int
    public let errorRate: Double
    public let totalInputTokens: Int
    public let totalOutputTokens: Int
    public let totalCacheReadTokens: Int
    public let totalCacheWriteTokens: Int
    public let cacheRate: Double
    public let cacheSavings: Double
    public let totalCost: Double
    public let unpricedRequests: Int
    public let totalPremiumRequests: Double
    @NullEncodable public var totalAiuNano: Double?
    @NullEncodable public var avgDuration: Double?
    @NullEncodable public var avgTtft: Double?
    @NullEncodable public var avgTokensPerSecond: Double?
    public let firstTimestamp: Int64
    public let lastTimestamp: Int64

    public init(
        totalRequests: Int,
        successfulRequests: Int,
        failedRequests: Int,
        errorRate: Double,
        totalInputTokens: Int,
        totalOutputTokens: Int,
        totalCacheReadTokens: Int,
        totalCacheWriteTokens: Int,
        cacheRate: Double,
        cacheSavings: Double,
        totalCost: Double,
        unpricedRequests: Int,
        totalPremiumRequests: Double,
        totalAiuNano: Double?,
        avgDuration: Double?,
        avgTtft: Double?,
        avgTokensPerSecond: Double?,
        firstTimestamp: Int64,
        lastTimestamp: Int64
    ) {
        self.totalRequests = totalRequests
        self.successfulRequests = successfulRequests
        self.failedRequests = failedRequests
        self.errorRate = errorRate
        self.totalInputTokens = totalInputTokens
        self.totalOutputTokens = totalOutputTokens
        self.totalCacheReadTokens = totalCacheReadTokens
        self.totalCacheWriteTokens = totalCacheWriteTokens
        self.cacheRate = cacheRate
        self.cacheSavings = cacheSavings
        self.totalCost = totalCost
        self.unpricedRequests = unpricedRequests
        self.totalPremiumRequests = totalPremiumRequests
        self._totalAiuNano = NullEncodable(wrappedValue: totalAiuNano)
        self._avgDuration = NullEncodable(wrappedValue: avgDuration)
        self._avgTtft = NullEncodable(wrappedValue: avgTtft)
        self._avgTokensPerSecond = NullEncodable(wrappedValue: avgTokensPerSecond)
        self.firstTimestamp = firstTimestamp
        self.lastTimestamp = lastTimestamp
    }
}

public struct OmpStatsModelStats: Codable, Sendable, Equatable {
    public let model: String
    public let provider: String
    public let totalRequests: Int
    public let successfulRequests: Int
    public let failedRequests: Int
    public let errorRate: Double
    public let totalInputTokens: Int
    public let totalOutputTokens: Int
    public let totalCacheReadTokens: Int
    public let totalCacheWriteTokens: Int
    public let cacheRate: Double
    public let cacheSavings: Double
    public let totalCost: Double
    public let unpricedRequests: Int
    public let totalPremiumRequests: Double
    @NullEncodable public var totalAiuNano: Double?
    @NullEncodable public var avgDuration: Double?
    @NullEncodable public var avgTtft: Double?
    @NullEncodable public var avgTokensPerSecond: Double?
    public let firstTimestamp: Int64
    public let lastTimestamp: Int64

    init(model: String, provider: String, agg: OmpStatsAggregated) {
        self.model = model
        self.provider = provider
        self.totalRequests = agg.totalRequests
        self.successfulRequests = agg.successfulRequests
        self.failedRequests = agg.failedRequests
        self.errorRate = agg.errorRate
        self.totalInputTokens = agg.totalInputTokens
        self.totalOutputTokens = agg.totalOutputTokens
        self.totalCacheReadTokens = agg.totalCacheReadTokens
        self.totalCacheWriteTokens = agg.totalCacheWriteTokens
        self.cacheRate = agg.cacheRate
        self.cacheSavings = agg.cacheSavings
        self.totalCost = agg.totalCost
        self.unpricedRequests = agg.unpricedRequests
        self.totalPremiumRequests = agg.totalPremiumRequests
        self._totalAiuNano = NullEncodable(wrappedValue: agg.totalAiuNano)
        self._avgDuration = NullEncodable(wrappedValue: agg.avgDuration)
        self._avgTtft = NullEncodable(wrappedValue: agg.avgTtft)
        self._avgTokensPerSecond = NullEncodable(wrappedValue: agg.avgTokensPerSecond)
        self.firstTimestamp = agg.firstTimestamp
        self.lastTimestamp = agg.lastTimestamp
    }
}

public struct OmpStatsFolderStats: Codable, Sendable, Equatable {
    public let folder: String
    public let totalRequests: Int
    public let successfulRequests: Int
    public let failedRequests: Int
    public let errorRate: Double
    public let totalInputTokens: Int
    public let totalOutputTokens: Int
    public let totalCacheReadTokens: Int
    public let totalCacheWriteTokens: Int
    public let cacheRate: Double
    public let cacheSavings: Double
    public let totalCost: Double
    public let unpricedRequests: Int
    public let totalPremiumRequests: Double
    @NullEncodable public var totalAiuNano: Double?
    @NullEncodable public var avgDuration: Double?
    @NullEncodable public var avgTtft: Double?
    @NullEncodable public var avgTokensPerSecond: Double?
    public let firstTimestamp: Int64
    public let lastTimestamp: Int64

    init(folder: String, agg: OmpStatsAggregated) {
        self.folder = folder
        self.totalRequests = agg.totalRequests
        self.successfulRequests = agg.successfulRequests
        self.failedRequests = agg.failedRequests
        self.errorRate = agg.errorRate
        self.totalInputTokens = agg.totalInputTokens
        self.totalOutputTokens = agg.totalOutputTokens
        self.totalCacheReadTokens = agg.totalCacheReadTokens
        self.totalCacheWriteTokens = agg.totalCacheWriteTokens
        self.cacheRate = agg.cacheRate
        self.cacheSavings = agg.cacheSavings
        self.totalCost = agg.totalCost
        self.unpricedRequests = agg.unpricedRequests
        self.totalPremiumRequests = agg.totalPremiumRequests
        self._totalAiuNano = NullEncodable(wrappedValue: agg.totalAiuNano)
        self._avgDuration = NullEncodable(wrappedValue: agg.avgDuration)
        self._avgTtft = NullEncodable(wrappedValue: agg.avgTtft)
        self._avgTokensPerSecond = NullEncodable(wrappedValue: agg.avgTokensPerSecond)
        self.firstTimestamp = agg.firstTimestamp
        self.lastTimestamp = agg.lastTimestamp
    }
}

public struct OmpStatsAgentTypeStats: Codable, Sendable, Equatable {
    public let agentType: String
    public let totalRequests: Int
    public let totalInputTokens: Int
    public let totalOutputTokens: Int
    public let totalCacheReadTokens: Int
    public let totalCacheWriteTokens: Int
    public let totalCost: Double
}

public struct OmpStatsSideChannelStats: Codable, Sendable, Equatable {
    public let category: String
    public let decision: Bool
    public let totalRequests: Int
    public let totalInputTokens: Int
    public let totalOutputTokens: Int
    public let totalCacheReadTokens: Int
    public let totalCacheWriteTokens: Int
    public let totalCost: Double
}

public struct OmpStatsTimeSeriesPoint: Codable, Sendable, Equatable {
    public let timestamp: Int64
    public let requests: Int
    public let errors: Int
    public let tokens: Int
    public let cost: Double
}

public struct OmpStatsModelTimeSeriesPoint: Codable, Sendable, Equatable {
    public let timestamp: Int64
    public let model: String
    public let provider: String
    public let requests: Int
}

public struct OmpStatsModelPerformancePoint: Codable, Sendable, Equatable {
    public let timestamp: Int64
    public let model: String
    public let provider: String
    public let requests: Int
    @NullEncodable public var avgTtft: Double?
    @NullEncodable public var avgTokensPerSecond: Double?

    public init(
        timestamp: Int64,
        model: String,
        provider: String,
        requests: Int,
        avgTtft: Double?,
        avgTokensPerSecond: Double?
    ) {
        self.timestamp = timestamp
        self.model = model
        self.provider = provider
        self.requests = requests
        self._avgTtft = NullEncodable(wrappedValue: avgTtft)
        self._avgTokensPerSecond = NullEncodable(wrappedValue: avgTokensPerSecond)
    }
}

public struct OmpStatsCostTimeSeriesPoint: Codable, Sendable, Equatable {
    public let timestamp: Int64
    public let model: String
    public let provider: String
    public let cost: Double
    public let unpricedRequests: Int
    public let costInput: Double
    public let costOutput: Double
    public let costCacheRead: Double
    public let costCacheWrite: Double
    public let requests: Int
}

public struct OmpStatsOverview: Codable, Sendable, Equatable {
    public let overall: OmpStatsAggregated
    public let byAgentType: [OmpStatsAgentTypeStats]
    public let bySideChannel: [OmpStatsSideChannelStats]
    public let timeSeries: [OmpStatsTimeSeriesPoint]
}

public struct OmpStatsDashboard: Codable, Sendable, Equatable {
    public let overall: OmpStatsAggregated
    public let byModel: [OmpStatsModelStats]
    public let byFolder: [OmpStatsFolderStats]
    public let byAgentType: [OmpStatsAgentTypeStats]
    public let bySideChannel: [OmpStatsSideChannelStats]
    public let timeSeries: [OmpStatsTimeSeriesPoint]
    public let modelSeries: [OmpStatsModelTimeSeriesPoint]
    public let modelPerformanceSeries: [OmpStatsModelPerformancePoint]
    public let costSeries: [OmpStatsCostTimeSeriesPoint]
}

public struct OmpStatsModelDashboard: Codable, Sendable, Equatable {
    public let byModel: [OmpStatsModelStats]
    public let modelSeries: [OmpStatsModelTimeSeriesPoint]
    public let modelPerformanceSeries: [OmpStatsModelPerformancePoint]
}

public struct OmpStatsCostDashboard: Codable, Sendable, Equatable {
    public let costSeries: [OmpStatsCostTimeSeriesPoint]
}

public struct OmpStatsProviderAggregate: Codable, Sendable, Equatable {
    public let provider: String
    public let totalRequests: Int
    public let failedRequests: Int
    public let models: Int
    public let totalInputTokens: Int
    public let totalOutputTokens: Int
    public let totalCacheReadTokens: Int
    public let totalCacheWriteTokens: Int
    public let totalTokens: Int
    public let totalCost: Double
    public let unpricedRequests: Int
    public let totalPremiumRequests: Double
    @NullEncodable public var totalAiuNano: Double?
    @NullEncodable public var avgTokensPerSecond: Double?

    public init(
        provider: String,
        totalRequests: Int,
        failedRequests: Int,
        models: Int,
        totalInputTokens: Int,
        totalOutputTokens: Int,
        totalCacheReadTokens: Int,
        totalCacheWriteTokens: Int,
        totalTokens: Int,
        totalCost: Double,
        unpricedRequests: Int,
        totalPremiumRequests: Double,
        totalAiuNano: Double?,
        avgTokensPerSecond: Double?
    ) {
        self.provider = provider
        self.totalRequests = totalRequests
        self.failedRequests = failedRequests
        self.models = models
        self.totalInputTokens = totalInputTokens
        self.totalOutputTokens = totalOutputTokens
        self.totalCacheReadTokens = totalCacheReadTokens
        self.totalCacheWriteTokens = totalCacheWriteTokens
        self.totalTokens = totalTokens
        self.totalCost = totalCost
        self.unpricedRequests = unpricedRequests
        self.totalPremiumRequests = totalPremiumRequests
        self._totalAiuNano = NullEncodable(wrappedValue: totalAiuNano)
        self._avgTokensPerSecond = NullEncodable(wrappedValue: avgTokensPerSecond)
    }
}

public struct OmpStatsProviderHourlyPoint: Codable, Sendable, Equatable {
    public let provider: String
    public let hour: Int
    public let totalTokens: Int
    public let outputTokens: Int
    public let requests: Int
}

public struct OmpStatsProviderTimeSeriesPoint: Codable, Sendable, Equatable {
    public let timestamp: Int64
    public let provider: String
    public let totalTokens: Int
    public let cost: Double
    public let unpricedRequests: Int
    public let requests: Int
}

public struct OmpStatsProviderDashboard: Codable, Sendable, Equatable {
    public let providers: [OmpStatsProviderAggregate]
    public let hourly: [OmpStatsProviderHourlyPoint]
    public let series: [OmpStatsProviderTimeSeriesPoint]
}

public struct OmpStatsToolUsage: Codable, Sendable, Equatable {
    public let tool: String
    public let calls: Int
    public let errors: Int
    public let argsChars: Int
    public let resultChars: Int
    public let totalTokensShare: Double
    public let outputTokensShare: Double
    public let costShare: Double
    public let unpricedRequestsShare: Double
    public let lastUsed: Int64
}

public struct OmpStatsToolModelUsage: Codable, Sendable, Equatable {
    public let tool: String
    public let model: String
    public let provider: String
    public let calls: Int
    public let errors: Int
    public let argsChars: Int
    public let resultChars: Int
    public let totalTokensShare: Double
    public let outputTokensShare: Double
    public let costShare: Double
    public let unpricedRequestsShare: Double
    public let lastUsed: Int64
}

public struct OmpStatsToolTimeSeriesPoint: Codable, Sendable, Equatable {
    public let timestamp: Int64
    public let tool: String
    public let calls: Int
    public let errors: Int
}

public struct OmpStatsToolDashboard: Codable, Sendable, Equatable {
    public let byTool: [OmpStatsToolUsage]
    public let byToolModel: [OmpStatsToolModelUsage]
    public let series: [OmpStatsToolTimeSeriesPoint]
}

public struct OmpStatsUsageCost: Codable, Sendable, Equatable {
    public let input: Double
    public let output: Double
    public let cacheRead: Double
    public let cacheWrite: Double
    public let total: Double
}

public struct OmpStatsAiuUsage: Codable, Sendable, Equatable {
    public let nano: Double
}

public struct OmpStatsUsage: Codable, Sendable, Equatable {
    public let input: Int
    public let output: Int
    public let cacheRead: Int
    public let cacheWrite: Int
    public let totalTokens: Int
    public let premiumRequests: Double
    public let aiu: OmpStatsAiuUsage?
    public let cost: OmpStatsUsageCost
}

public struct OmpStatsMessageStats: Codable, Sendable, Equatable {
    public let id: Int
    public let sessionFile: String
    public let entryId: String
    public let folder: String
    public let model: String
    public let provider: String
    public let api: String
    public let timestamp: Int64
    @NullEncodable public var duration: Double?
    @NullEncodable public var ttft: Double?
    public let stopReason: String
    @NullEncodable public var errorMessage: String?
    public let usage: OmpStatsUsage
    public let costUnpriced: Bool

    public init(
        id: Int,
        sessionFile: String,
        entryId: String,
        folder: String,
        model: String,
        provider: String,
        api: String,
        timestamp: Int64,
        duration: Double?,
        ttft: Double?,
        stopReason: String,
        errorMessage: String?,
        usage: OmpStatsUsage,
        costUnpriced: Bool
    ) {
        self.id = id
        self.sessionFile = sessionFile
        self.entryId = entryId
        self.folder = folder
        self.model = model
        self.provider = provider
        self.api = api
        self.timestamp = timestamp
        self._duration = NullEncodable(wrappedValue: duration)
        self._ttft = NullEncodable(wrappedValue: ttft)
        self.stopReason = stopReason
        self._errorMessage = NullEncodable(wrappedValue: errorMessage)
        self.usage = usage
        self.costUnpriced = costUnpriced
    }
}

public struct OmpStatsLiveSyncStatus: Codable, Sendable, Equatable {
    public let phase: String
    public let current: Int
    public let total: Int
    public let processed: Int
    @NullEncodable public var lastSyncedAt: Int64?
    @NullEncodable public var error: String?

    public init(
        phase: String,
        current: Int,
        total: Int,
        processed: Int,
        lastSyncedAt: Int64?,
        error: String?
    ) {
        self.phase = phase
        self.current = current
        self.total = total
        self.processed = processed
        self._lastSyncedAt = NullEncodable(wrappedValue: lastSyncedAt)
        self._error = NullEncodable(wrappedValue: error)
    }
}

public struct OmpStatsLiveStatus: Codable, Sendable, Equatable {
    public let version: Int
    public let sync: OmpStatsLiveSyncStatus
    public let indexingHours: Int
}

public struct OmpStatsFrustrationCounts: Codable, Sendable, Equatable {
    public let messages: Int
    public let judged: Int
    public let annoyed: Int
    public let atAssistant: Int
    public let angry: Int
}

public struct OmpStatsFrustrationModelStats: Codable, Sendable, Equatable {
    public let key: String
    public let label: String
    public let modelClass: String
    @NullEncodable public var family: String?
    @NullEncodable public var revision: String?
    public let models: [String]
    public let firstSeen: Int64
    public let messages: Int
    public let judged: Int
    public let annoyed: Int
    public let atAssistant: Int
    public let angry: Int

    public init(
        key: String,
        label: String,
        modelClass: String,
        family: String?,
        revision: String?,
        models: [String],
        firstSeen: Int64,
        messages: Int,
        judged: Int,
        annoyed: Int,
        atAssistant: Int,
        angry: Int
    ) {
        self.key = key
        self.label = label
        self.modelClass = modelClass
        self._family = NullEncodable(wrappedValue: family)
        self._revision = NullEncodable(wrappedValue: revision)
        self.models = models
        self.firstSeen = firstSeen
        self.messages = messages
        self.judged = judged
        self.annoyed = annoyed
        self.atAssistant = atAssistant
        self.angry = angry
    }
}

public struct OmpStatsFrustrationJobStatus: Codable, Sendable, Equatable {
    public let state: String
    public let total: Int
    public let done: Int
    public let failed: Int
    public let cost: Double
    @NullEncodable public var judge: String?
    @NullEncodable public var error: String?
    @NullEncodable public var startedAt: Int64?
    @NullEncodable public var finishedAt: Int64?
    public let concurrency: Int

    public static let idle = OmpStatsFrustrationJobStatus(
        state: "idle",
        total: 0,
        done: 0,
        failed: 0,
        cost: 0,
        judge: nil,
        error: nil,
        startedAt: nil,
        finishedAt: nil,
        concurrency: 0
    )

    public init(
        state: String,
        total: Int,
        done: Int,
        failed: Int,
        cost: Double,
        judge: String?,
        error: String?,
        startedAt: Int64?,
        finishedAt: Int64?,
        concurrency: Int
    ) {
        self.state = state
        self.total = total
        self.done = done
        self.failed = failed
        self.cost = cost
        self._judge = NullEncodable(wrappedValue: judge)
        self._error = NullEncodable(wrappedValue: error)
        self._startedAt = NullEncodable(wrappedValue: startedAt)
        self._finishedAt = NullEncodable(wrappedValue: finishedAt)
        self.concurrency = concurrency
    }
}

public struct OmpStatsFrustrationDashboard: Codable, Sendable, Equatable {
    public let overall: OmpStatsFrustrationCounts
    public let byModel: [OmpStatsFrustrationModelStats]
    public let judgeAvailable: Bool
    public let job: OmpStatsFrustrationJobStatus
}

public struct OmpStatsGainSourceTotals: Codable, Sendable, Equatable {
    public let savedTokens: Int
    public let savedBytes: Int
    public let hits: Int
    public let outputBytes: Int
    public let originalBytes: Int
    @NullEncodable public var reductionPercent: Double?

    public init(
        savedTokens: Int,
        savedBytes: Int,
        hits: Int,
        outputBytes: Int,
        originalBytes: Int,
        reductionPercent: Double?
    ) {
        self.savedTokens = savedTokens
        self.savedBytes = savedBytes
        self.hits = hits
        self.outputBytes = outputBytes
        self.originalBytes = originalBytes
        self._reductionPercent = NullEncodable(wrappedValue: reductionPercent)
    }
}

public struct OmpStatsGainTimeSeriesPoint: Codable, Sendable, Equatable {
    public let date: String
    public let snapcompact: Int
    public let compaction: Int
    public let total: Int
}

public struct OmpStatsGainBySource: Codable, Sendable, Equatable {
    public let snapcompact: OmpStatsGainSourceTotals
    public let compaction: OmpStatsGainSourceTotals
}

public struct OmpStatsGainDashboard: Codable, Sendable, Equatable {
    public let overall: OmpStatsGainSourceTotals
    public let bySource: OmpStatsGainBySource
    public let timeSeries: [OmpStatsGainTimeSeriesPoint]
    @NullEncodable public var project: String?
    public let projects: [String]

    public init(
        overall: OmpStatsGainSourceTotals,
        bySource: OmpStatsGainBySource,
        timeSeries: [OmpStatsGainTimeSeriesPoint],
        project: String?,
        projects: [String]
    ) {
        self.overall = overall
        self.bySource = bySource
        self.timeSeries = timeSeries
        self._project = NullEncodable(wrappedValue: project)
        self.projects = projects
    }
}

public struct OmpStatsSessionSummary: Codable, Sendable, Equatable {
    public let file: String
    public let folder: String
    @NullEncodable public var title: String?
    public let startedAt: Int64
    public let endedAt: Int64
    public let requests: Int
    public let toolCalls: Int
    public let subagents: Int
    public let totalTokens: Int
    public let costTotal: Double
    public let unpricedRequests: Int
    public let models: [String]

    public init(
        file: String,
        folder: String,
        title: String?,
        startedAt: Int64,
        endedAt: Int64,
        requests: Int,
        toolCalls: Int,
        subagents: Int,
        totalTokens: Int,
        costTotal: Double,
        unpricedRequests: Int,
        models: [String]
    ) {
        self.file = file
        self.folder = folder
        self._title = NullEncodable(wrappedValue: title)
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.requests = requests
        self.toolCalls = toolCalls
        self.subagents = subagents
        self.totalTokens = totalTokens
        self.costTotal = costTotal
        self.unpricedRequests = unpricedRequests
        self.models = models
    }
}

public struct OmpStatsTraceSpan: Codable, Sendable, Equatable {
    public let id: String
    public let kind: String
    public let start: Int64
    public let end: Int64
    public let label: String
    public let detail: String?
    public let entryId: String?
    public let toolCallId: String?
    public let model: String?
    public let tokens: Int?
    public let cost: Double?
    public let ttft: Double?
    public let isError: Bool?
    public let unterminated: Bool?
    public let childTrackId: String?
}

public struct OmpStatsTraceMarker: Codable, Sendable, Equatable {
    public let time: Int64
    public let kind: String
    public let label: String
}

public struct OmpStatsTraceTrack: Codable, Sendable, Equatable {
    public let id: String
    @NullEncodable public var parentId: String?
    public let label: String
    @NullEncodable public var agent: String?
    @NullEncodable public var model: String?
    public let file: String
    public let spans: [OmpStatsTraceSpan]
    public let markers: [OmpStatsTraceMarker]

    public init(
        id: String,
        parentId: String?,
        label: String,
        agent: String?,
        model: String?,
        file: String,
        spans: [OmpStatsTraceSpan],
        markers: [OmpStatsTraceMarker]
    ) {
        self.id = id
        self._parentId = NullEncodable(wrappedValue: parentId)
        self.label = label
        self._agent = NullEncodable(wrappedValue: agent)
        self._model = NullEncodable(wrappedValue: model)
        self.file = file
        self.spans = spans
        self.markers = markers
    }
}

public struct OmpStatsTraceToolStat: Codable, Sendable, Equatable {
    public let tool: String
    public let calls: Int
    public let errors: Int
    public let totalMs: Int64
    public let maxMs: Int64
}

public struct OmpStatsTraceSummary: Codable, Sendable, Equatable {
    public let wallMs: Int64
    public let modelMs: Int64
    public let toolMs: Int64
    public let idleMs: Int64
    public let turns: Int
    public let requests: Int
    public let toolCalls: Int
    public let subagents: Int
    public let totalTokens: Int
    public let costTotal: Double
    public let unpricedRequests: Int
    public let toolStats: [OmpStatsTraceToolStat]
}

public struct OmpStatsSessionTrace: Codable, Sendable, Equatable {
    public let file: String
    @NullEncodable public var title: String?
    @NullEncodable public var cwd: String?
    public let startedAt: Int64
    public let endedAt: Int64
    public let mtimeMs: Int64
    public let etag: String
    public let tracks: [OmpStatsTraceTrack]
    public let summary: OmpStatsTraceSummary

    public init(
        file: String,
        title: String?,
        cwd: String?,
        startedAt: Int64,
        endedAt: Int64,
        mtimeMs: Int64,
        etag: String,
        tracks: [OmpStatsTraceTrack],
        summary: OmpStatsTraceSummary
    ) {
        self.file = file
        self._title = NullEncodable(wrappedValue: title)
        self._cwd = NullEncodable(wrappedValue: cwd)
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.mtimeMs = mtimeMs
        self.etag = etag
        self.tracks = tracks
        self.summary = summary
    }
}

public struct OmpStatsSpotlightEstimate: Codable, Sendable, Equatable {
    @NullEncodable public var value: Double?
    @NullEncodable public var lo: Double?
    @NullEncodable public var hi: Double?

    public static let empty = OmpStatsSpotlightEstimate(value: nil, lo: nil, hi: nil)

    public init(value: Double?, lo: Double?, hi: Double?) {
        self._value = NullEncodable(wrappedValue: value)
        self._lo = NullEncodable(wrappedValue: lo)
        self._hi = NullEncodable(wrappedValue: hi)
    }
}

public struct OmpStatsSpotlightGross: Codable, Sendable, Equatable {
    public let results: Int
    public let shaped: Int
    public let inTokens: Int
    public let plainTokens: Int
    public let outTokens: Int
    public let savedTokens: Int
    public let fullSavedTokens: Int
    @NullEncodable public var ofToolOutput: Double?
    @NullEncodable public var ofSessionTokens: Double?
    public let byTool: [String]
    public let estimatedPlain: Int
    public let widerThanPlain: Int

    public static let empty = OmpStatsSpotlightGross(
        results: 0,
        shaped: 0,
        inTokens: 0,
        plainTokens: 0,
        outTokens: 0,
        savedTokens: 0,
        fullSavedTokens: 0,
        ofToolOutput: nil,
        ofSessionTokens: nil,
        byTool: [],
        estimatedPlain: 0,
        widerThanPlain: 0
    )

    public init(
        results: Int,
        shaped: Int,
        inTokens: Int,
        plainTokens: Int,
        outTokens: Int,
        savedTokens: Int,
        fullSavedTokens: Int,
        ofToolOutput: Double?,
        ofSessionTokens: Double?,
        byTool: [String],
        estimatedPlain: Int,
        widerThanPlain: Int
    ) {
        self.results = results
        self.shaped = shaped
        self.inTokens = inTokens
        self.plainTokens = plainTokens
        self.outTokens = outTokens
        self.savedTokens = savedTokens
        self.fullSavedTokens = fullSavedTokens
        self._ofToolOutput = NullEncodable(wrappedValue: ofToolOutput)
        self._ofSessionTokens = NullEncodable(wrappedValue: ofSessionTokens)
        self.byTool = byTool
        self.estimatedPlain = estimatedPlain
        self.widerThanPlain = widerThanPlain
    }
}

public struct OmpStatsSpotlightRecoveryTotals: Codable, Sendable, Equatable {
    public let events: Int
    public let tokens: Int
    public let turns: Int
    public let turnsUsd: Double
    public let usd: Double

    public static let empty = OmpStatsSpotlightRecoveryTotals(events: 0, tokens: 0, turns: 0, turnsUsd: 0, usd: 0)
}

public struct OmpStatsSpotlightRecoveryByKind: Codable, Sendable, Equatable {
    public let artifact: OmpStatsSpotlightRecoveryTotals
    public let reread: OmpStatsSpotlightRecoveryTotals
    public let rerun: OmpStatsSpotlightRecoveryTotals

    public static let empty = OmpStatsSpotlightRecoveryByKind(
        artifact: .empty,
        reread: .empty,
        rerun: .empty
    )
}

public struct OmpStatsSpotlightClawback: Codable, Sendable, Equatable {
    public let events: Int
    public let tokens: Int
    public let turns: Int
    public let turnsUsd: Double
    public let usd: Double
    public let withHidden: Int
    public let recovered: Int
    public let byKind: OmpStatsSpotlightRecoveryByKind
    public let netTokens: Int

    public static let empty = OmpStatsSpotlightClawback(
        events: 0,
        tokens: 0,
        turns: 0,
        turnsUsd: 0,
        usd: 0,
        withHidden: 0,
        recovered: 0,
        byKind: .empty,
        netTokens: 0
    )
}

public struct OmpStatsSpotlightCompounding: Codable, Sendable, Equatable {
    public let avoidedTokens: Int
    public let recoveredCarriedTokens: Int
    public let promptTokens: Int
    @NullEncodable public var avoidedShare: Double?
    public let savedUsd: Double
    public let recoveryUsd: Double
    public let spotlightUsd: Double
    public let netUsd: Double
    public let shapeMs: Double

    public static let empty = OmpStatsSpotlightCompounding(
        avoidedTokens: 0,
        recoveredCarriedTokens: 0,
        promptTokens: 0,
        avoidedShare: nil,
        savedUsd: 0,
        recoveryUsd: 0,
        spotlightUsd: 0,
        netUsd: 0,
        shapeMs: 0
    )

    public init(
        avoidedTokens: Int,
        recoveredCarriedTokens: Int,
        promptTokens: Int,
        avoidedShare: Double?,
        savedUsd: Double,
        recoveryUsd: Double,
        spotlightUsd: Double,
        netUsd: Double,
        shapeMs: Double
    ) {
        self.avoidedTokens = avoidedTokens
        self.recoveredCarriedTokens = recoveredCarriedTokens
        self.promptTokens = promptTokens
        self._avoidedShare = NullEncodable(wrappedValue: avoidedShare)
        self.savedUsd = savedUsd
        self.recoveryUsd = recoveryUsd
        self.spotlightUsd = spotlightUsd
        self.netUsd = netUsd
        self.shapeMs = shapeMs
    }
}

public struct OmpStatsSpotlightAdjusted: Codable, Sendable, Equatable {
    public let byTool: [String]
    public let excessTokens: OmpStatsSpotlightEstimate
    public let netTokens: OmpStatsSpotlightEstimate
    public let netUsd: OmpStatsSpotlightEstimate
    public let minHoldouts: Int

    public static let empty = OmpStatsSpotlightAdjusted(
        byTool: [],
        excessTokens: .empty,
        netTokens: .empty,
        netUsd: .empty,
        minHoldouts: 5
    )
}

public struct OmpStatsSpotlightRankingSources: Codable, Sendable, Equatable {
    public let reread: Int
    public let edit: Int

    public static let empty = OmpStatsSpotlightRankingSources(reread: 0, edit: 0)
}

public struct OmpStatsSpotlightRanking: Codable, Sendable, Equatable {
    public let cells: [String]
    public let position: [String]
    public let sources: OmpStatsSpotlightRankingSources

    public static let empty = OmpStatsSpotlightRanking(cells: [], position: [], sources: .empty)
}

public struct OmpStatsSpotlightTimeCost: Codable, Sendable, Equatable {
    public let agentMs: Double
    public let fetchBackTurns: Int
    public let fetchBackMs: Double
    public let shapeMs: Double
    @NullEncodable public var share: Double?

    public static let empty = OmpStatsSpotlightTimeCost(
        agentMs: 0,
        fetchBackTurns: 0,
        fetchBackMs: 0,
        shapeMs: 0,
        share: nil
    )

    public init(agentMs: Double, fetchBackTurns: Int, fetchBackMs: Double, shapeMs: Double, share: Double?) {
        self.agentMs = agentMs
        self.fetchBackTurns = fetchBackTurns
        self.fetchBackMs = fetchBackMs
        self.shapeMs = shapeMs
        self._share = NullEncodable(wrappedValue: share)
    }
}

public struct OmpStatsSpotlightOverhead: Codable, Sendable, Equatable {
    public let results: Int
    @NullEncodable public var shapeMsP50: Double?
    @NullEncodable public var shapeMsP90: Double?
    @NullEncodable public var spotlightMsP50: Double?
    @NullEncodable public var spotlightMsP90: Double?
    @NullEncodable public var failureRate: Double?
    public let failureCauses: [String]
    public let failedWaitMs: Double
    public let spotlightUsd: Double

    public static let empty = OmpStatsSpotlightOverhead(
        results: 0,
        shapeMsP50: nil,
        shapeMsP90: nil,
        spotlightMsP50: nil,
        spotlightMsP90: nil,
        failureRate: nil,
        failureCauses: [],
        failedWaitMs: 0,
        spotlightUsd: 0
    )

    public init(
        results: Int,
        shapeMsP50: Double?,
        shapeMsP90: Double?,
        spotlightMsP50: Double?,
        spotlightMsP90: Double?,
        failureRate: Double?,
        failureCauses: [String],
        failedWaitMs: Double,
        spotlightUsd: Double
    ) {
        self.results = results
        self._shapeMsP50 = NullEncodable(wrappedValue: shapeMsP50)
        self._shapeMsP90 = NullEncodable(wrappedValue: shapeMsP90)
        self._spotlightMsP50 = NullEncodable(wrappedValue: spotlightMsP50)
        self._spotlightMsP90 = NullEncodable(wrappedValue: spotlightMsP90)
        self._failureRate = NullEncodable(wrappedValue: failureRate)
        self.failureCauses = failureCauses
        self.failedWaitMs = failedWaitMs
        self.spotlightUsd = spotlightUsd
    }
}

public struct OmpStatsSpotlightDashboard: Codable, Sendable, Equatable {
    public let sessions: Int
    @NullEncodable public var experimentStart: Int64?
    public let gross: OmpStatsSpotlightGross
    public let clawback: OmpStatsSpotlightClawback
    public let compounding: OmpStatsSpotlightCompounding
    public let series: [String]
    public let share: [String]
    public let recent: [String]
    public let sessionList: [String]
    public let holdouts: Int
    public let scoreFree: Int
    public let adjusted: OmpStatsSpotlightAdjusted
    public let ranking: OmpStatsSpotlightRanking
    public let steps: [String]
    public let timeCost: OmpStatsSpotlightTimeCost
    public let coverage: [String]
    public let fetchBack: [String]
    public let economics: [String]
    public let gaps: [String]
    public let overhead: OmpStatsSpotlightOverhead

    public static let empty = OmpStatsSpotlightDashboard(
        sessions: 0,
        experimentStart: nil,
        gross: .empty,
        clawback: .empty,
        compounding: .empty,
        series: [],
        share: [],
        recent: [],
        sessionList: [],
        holdouts: 0,
        scoreFree: 0,
        adjusted: .empty,
        ranking: .empty,
        steps: [],
        timeCost: .empty,
        coverage: [],
        fetchBack: [],
        economics: [],
        gaps: [],
        overhead: .empty
    )

    public init(
        sessions: Int,
        experimentStart: Int64?,
        gross: OmpStatsSpotlightGross,
        clawback: OmpStatsSpotlightClawback,
        compounding: OmpStatsSpotlightCompounding,
        series: [String],
        share: [String],
        recent: [String],
        sessionList: [String],
        holdouts: Int,
        scoreFree: Int,
        adjusted: OmpStatsSpotlightAdjusted,
        ranking: OmpStatsSpotlightRanking,
        steps: [String],
        timeCost: OmpStatsSpotlightTimeCost,
        coverage: [String],
        fetchBack: [String],
        economics: [String],
        gaps: [String],
        overhead: OmpStatsSpotlightOverhead
    ) {
        self.sessions = sessions
        self._experimentStart = NullEncodable(wrappedValue: experimentStart)
        self.gross = gross
        self.clawback = clawback
        self.compounding = compounding
        self.series = series
        self.share = share
        self.recent = recent
        self.sessionList = sessionList
        self.holdouts = holdouts
        self.scoreFree = scoreFree
        self.adjusted = adjusted
        self.ranking = ranking
        self.steps = steps
        self.timeCost = timeCost
        self.coverage = coverage
        self.fetchBack = fetchBack
        self.economics = economics
        self.gaps = gaps
        self.overhead = overhead
    }
}

public enum OmpStatsTraceError: Error, Sendable, Equatable {
    case invalidPath(String)
    case notFound(String)
}

// MARK: - Internal Parsed Structures

private struct ParsedMessageRecord: Sendable {
    var assignedId: Int
    let sessionFile: String
    let entryId: String
    let folder: String
    let model: String
    let provider: String
    let api: String
    let timestamp: Int64
    let duration: Double?
    let ttft: Double?
    let stopReason: String
    let errorMessage: String?
    let usage: OmpStatsUsage
    let costUnpriced: Bool
    let noCacheInputCost: Double
    let cachedPromptCost: Double
    let agentType: String
    let purpose: String?
}

private struct ParsedToolCallRecord: Sendable {
    let sessionFile: String
    let entryId: String
    let toolCallId: String
    let folder: String
    let toolName: String
    let model: String
    let provider: String
    let timestamp: Int64
    let agentType: String
    let callsInTurn: Int
    let argsChars: Int
    var resultChars: Int
    var isError: Bool
}

private struct ParsedUserMessageRecord: Sendable {
    let sessionFile: String
    let entryId: String
    let folder: String
    let timestamp: Int64
    var model: String?
    var provider: String?
    let proseNonEmpty: Bool
    let yelling: Int
    let profanity: Int
    let anguish: Int
    let negation: Int
    let repetition: Int
    let blame: Int
}

private struct ParsedCompactionRecord: Sendable {
    let sessionFile: String
    let entryId: String
    let folder: String
    let timestamp: Int64
    let tokensBefore: Int
    let tokensAfter: Int
}

private struct ParsedSessionFile: Sendable {
    let filePath: String
    let mtimeMs: Int64
    let size: UInt64
    let agentType: String
    let folder: String
    let title: String?
    let cwd: String?
    let startedAt: Int64
    let endedAt: Int64
    let messages: [ParsedMessageRecord]
    let toolCalls: [ParsedToolCallRecord]
    let userMessages: [ParsedUserMessageRecord]
    let compactions: [ParsedCompactionRecord]
    let models: Set<String>
    let conversationRequestCount: Int
    let totalTokensSum: Int
    let totalCostSum: Double
    let unpricedCount: Int
}

private struct CachedSessionEntry: Sendable {
    let mtimeMs: Int64
    let size: UInt64
    let parsed: ParsedSessionFile
}

// MARK: - Store Actor

/// Pure-Swift session JSONL parser and aggregator powering the embedded `omp stats` dashboard.
public actor OmpStatsStore {
    private let sessionsDirectory: URL
    private let resolvedSessionsRootPath: String
    private let nowProvider: @Sendable () -> Date

    private var cache: [String: CachedSessionEntry] = [:]
    private var idByEntryKey: [String: Int] = [:]
    private var nextMessageId: Int = 1
    private var hasSyncedOnce: Bool = false

    private var version: Int = 1
    private var lastSyncedAt: Int64?
    private var lastProcessedCount: Int = 0
    private var lastError: String?

    private static let maxTrackDepth = 6
    private static let traceEtagVersion = 6
    private static let labelMax = 80
    private static let detailMax = 160
    private static let listFoldLimit = 300
    private static let folderLimit = 2000

    public init(sessionsDirectory: URL, nowProvider: @escaping @Sendable () -> Date = { Date() }) {
        self.sessionsDirectory = sessionsDirectory
        let standardized = Self.canonicalizeDirectoryURL(sessionsDirectory)
        self.resolvedSessionsRootPath = standardized.path
        self.nowProvider = nowProvider
    }

    // MARK: - Sync & Status

    public func currentStatus() -> OmpStatsLiveStatus {
        OmpStatsLiveStatus(
            version: version,
            sync: OmpStatsLiveSyncStatus(
                phase: "idle",
                current: 0,
                total: 0,
                processed: lastProcessedCount,
                lastSyncedAt: lastSyncedAt,
                error: lastError
            ),
            indexingHours: 0
        )
    }

    /// Scans `sessionsDirectory` recursively for `.jsonl` files, re-parsing only new or modified files.
    @discardableResult
    public func sync() -> OmpStatsLiveStatus {
        let rootURL = URL(fileURLWithPath: resolvedSessionsRootPath, isDirectory: true)
        let discovered = discoverSessionFiles(under: rootURL)
        let discoveredSet = Set(discovered)
        var changed = false

        // Remove deleted files
        for existingPath in Array(cache.keys) where !discoveredSet.contains(existingPath) {
            cache.removeValue(forKey: existingPath)
            changed = true
        }

        var processedRows = 0
        let sortedPaths = discovered.sorted()
        for filePath in sortedPaths {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: filePath) else {
                continue
            }
            let modDate = (attrs[.modificationDate] as? Date) ?? Date(timeIntervalSince1970: 0)
            let mtimeMs = Int64((modDate.timeIntervalSince1970 * 1000.0).rounded())
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0

            if let cached = cache[filePath], cached.mtimeMs == mtimeMs, cached.size == size {
                continue
            }

            if var parsed = parseSessionFile(at: filePath, mtimeMs: mtimeMs, size: size) {
                var updatedMessages: [ParsedMessageRecord] = []
                updatedMessages.reserveCapacity(parsed.messages.count)
                for var msg in parsed.messages {
                    let key = "\(msg.sessionFile)\0\(msg.entryId)"
                    if let existingId = idByEntryKey[key] {
                        msg.assignedId = existingId
                    } else {
                        let newId = nextMessageId
                        nextMessageId += 1
                        idByEntryKey[key] = newId
                        msg.assignedId = newId
                    }
                    updatedMessages.append(msg)
                }
                parsed = ParsedSessionFile(
                    filePath: parsed.filePath,
                    mtimeMs: parsed.mtimeMs,
                    size: parsed.size,
                    agentType: parsed.agentType,
                    folder: parsed.folder,
                    title: parsed.title,
                    cwd: parsed.cwd,
                    startedAt: parsed.startedAt,
                    endedAt: parsed.endedAt,
                    messages: updatedMessages,
                    toolCalls: parsed.toolCalls,
                    userMessages: parsed.userMessages,
                    compactions: parsed.compactions,
                    models: parsed.models,
                    conversationRequestCount: parsed.conversationRequestCount,
                    totalTokensSum: parsed.totalTokensSum,
                    totalCostSum: parsed.totalCostSum,
                    unpricedCount: parsed.unpricedCount
                )
                cache[filePath] = CachedSessionEntry(mtimeMs: mtimeMs, size: size, parsed: parsed)
                processedRows += updatedMessages.count
                changed = true
            }
        }

        if changed && hasSyncedOnce {
            version += 1
        }
        hasSyncedOnce = true
        lastSyncedAt = Int64(nowProvider().timeIntervalSince1970 * 1000.0)
        lastProcessedCount = processedRows
        lastError = nil
        return currentStatus()
    }

    private func ensureSynced() {
        if !hasSyncedOnce {
            _ = sync()
        }
    }

    // MARK: - Range & Bucketing

    private enum TimeRangeKind: String {
        case oneHour = "1h"
        case twentyFourHours = "24h"
        case twoDays = "2d"
        case threeDays = "3d"
        case sevenDays = "7d"
        case thirtyDays = "30d"
        case ninetyDays = "90d"
        case all = "all"

        var spanMs: Int64? {
            switch self {
            case .oneHour: return 3_600_000
            case .twentyFourHours: return 86_400_000
            case .twoDays: return 2 * 86_400_000
            case .threeDays: return 3 * 86_400_000
            case .sevenDays: return 7 * 86_400_000
            case .thirtyDays: return 30 * 86_400_000
            case .ninetyDays: return 90 * 86_400_000
            case .all: return nil
            }
        }

        var bucketMs: Int64 {
            switch self {
            case .oneHour: return 300_000
            case .twentyFourHours, .twoDays, .threeDays: return 3_600_000
            case .sevenDays, .thirtyDays, .ninetyDays, .all: return 86_400_000
            }
        }

        var isDaily: Bool {
            bucketMs == 86_400_000
        }
    }

    private func resolveRange(_ raw: String?) -> (cutoff: Int64?, bucketMs: Int64, isDaily: Bool) {
        let normalized = (raw ?? "24h").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let kind = TimeRangeKind(rawValue: normalized) ?? .twentyFourHours
        let nowMs = Int64(nowProvider().timeIntervalSince1970 * 1000.0)
        let cutoff = kind.spanMs.map { nowMs - $0 }
        return (cutoff, kind.bucketMs, kind.isDaily)
    }

    private func bucketTimestamp(_ tsMs: Int64, bucketMs: Int64, daily: Bool) -> Int64 {
        if daily {
            let date = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
            let startOfDay = Calendar.current.startOfDay(for: date)
            return Int64((startOfDay.timeIntervalSince1970 * 1000.0).rounded())
        }
        return (tsMs / bucketMs) * bucketMs
    }

    private func localDateString(_ tsMs: Int64) -> String {
        let date = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
        let y = comps.year ?? 1970
        let m = comps.month ?? 1
        let d = comps.day ?? 1
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    // MARK: - Message Aggregation Helpers

    private func allMessages(cutoff: Int64?) -> [ParsedMessageRecord] {
        ensureSynced()
        var list: [ParsedMessageRecord] = []
        for entry in cache.values {
            for msg in entry.parsed.messages {
                if let cutoff, msg.timestamp < cutoff { continue }
                list.append(msg)
            }
        }
        return list
    }

    private func allToolCalls(cutoff: Int64?) -> [ParsedToolCallRecord] {
        ensureSynced()
        var list: [ParsedToolCallRecord] = []
        for entry in cache.values {
            for call in entry.parsed.toolCalls {
                if let cutoff, call.timestamp < cutoff { continue }
                list.append(call)
            }
        }
        return list
    }

    private func aggregateMessages(_ messages: [ParsedMessageRecord]) -> OmpStatsAggregated {
        if messages.isEmpty {
            return OmpStatsAggregated(
                totalRequests: 0,
                successfulRequests: 0,
                failedRequests: 0,
                errorRate: 0,
                totalInputTokens: 0,
                totalOutputTokens: 0,
                totalCacheReadTokens: 0,
                totalCacheWriteTokens: 0,
                cacheRate: 0,
                cacheSavings: 0,
                totalCost: 0,
                unpricedRequests: 0,
                totalPremiumRequests: 0,
                totalAiuNano: nil,
                avgDuration: nil,
                avgTtft: nil,
                avgTokensPerSecond: nil,
                firstTimestamp: 0,
                lastTimestamp: 0
            )
        }

        var totalRequests = 0
        var failedRequests = 0
        var inputTokens = 0
        var outputTokens = 0
        var cacheReadTokens = 0
        var cacheWriteTokens = 0
        var totalCost = 0.0
        var unpricedRequests = 0
        var premiumRequests = 0.0
        var aiuNanoSum = 0.0
        var hasAiu = false
        var noCacheInputCostSum = 0.0
        var cachedPromptCostSum = 0.0
        var durationSum = 0.0
        var durationCount = 0
        var ttftSum = 0.0
        var ttftCount = 0
        var tpsSum = 0.0
        var tpsCount = 0
        var firstTs = Int64.max
        var lastTs = Int64.min

        for msg in messages {
            totalRequests += 1
            if msg.stopReason == "error" {
                failedRequests += 1
            }
            inputTokens += msg.usage.input
            outputTokens += msg.usage.output
            cacheReadTokens += msg.usage.cacheRead
            cacheWriteTokens += msg.usage.cacheWrite
            totalCost += msg.usage.cost.total
            if isUnpriced(msg) {
                unpricedRequests += 1
            }
            premiumRequests += msg.usage.premiumRequests
            if let nano = msg.usage.aiu?.nano {
                aiuNanoSum += nano
                hasAiu = true
            }
            if msg.noCacheInputCost > 0 {
                noCacheInputCostSum += msg.noCacheInputCost
                cachedPromptCostSum += msg.cachedPromptCost
            }
            if let dur = msg.duration {
                durationSum += dur
                durationCount += 1
                if dur > 0 {
                    tpsSum += Double(msg.usage.output) * 1000.0 / dur
                    tpsCount += 1
                }
            }
            if let ttft = msg.ttft {
                ttftSum += ttft
                ttftCount += 1
            }
            if msg.timestamp < firstTs { firstTs = msg.timestamp }
            if msg.timestamp > lastTs { lastTs = msg.timestamp }
        }

        let cacheDenom = inputTokens + cacheReadTokens
        let cacheRate = cacheDenom > 0 ? Double(cacheReadTokens) / Double(cacheDenom) : 0
        let cacheSavings = noCacheInputCostSum > 0
            ? (noCacheInputCostSum - cachedPromptCostSum) / noCacheInputCostSum
            : 0

        return OmpStatsAggregated(
            totalRequests: totalRequests,
            successfulRequests: totalRequests - failedRequests,
            failedRequests: failedRequests,
            errorRate: totalRequests > 0 ? Double(failedRequests) / Double(totalRequests) : 0,
            totalInputTokens: inputTokens,
            totalOutputTokens: outputTokens,
            totalCacheReadTokens: cacheReadTokens,
            totalCacheWriteTokens: cacheWriteTokens,
            cacheRate: cacheRate,
            cacheSavings: cacheSavings,
            totalCost: totalCost,
            unpricedRequests: unpricedRequests,
            totalPremiumRequests: premiumRequests,
            totalAiuNano: hasAiu ? aiuNanoSum : nil,
            avgDuration: durationCount > 0 ? durationSum / Double(durationCount) : nil,
            avgTtft: ttftCount > 0 ? ttftSum / Double(ttftCount) : nil,
            avgTokensPerSecond: tpsCount > 0 ? tpsSum / Double(tpsCount) : nil,
            firstTimestamp: firstTs == Int64.max ? 0 : firstTs,
            lastTimestamp: lastTs == Int64.min ? 0 : lastTs
        )
    }

    private func isUnpriced(_ msg: ParsedMessageRecord) -> Bool {
        msg.usage.totalTokens > 0 && msg.usage.cost.total == 0 && (msg.provider == "xai-oauth" || msg.costUnpriced)
    }

    private func usageAttribution(for messages: [ParsedMessageRecord]) -> (
        byAgentType: [OmpStatsAgentTypeStats],
        bySideChannel: [OmpStatsSideChannelStats]
    ) {
        struct Totals {
            var requests = 0
            var input = 0
            var output = 0
            var cacheRead = 0
            var cacheWrite = 0
            var cost = 0.0
        }

        var agentTotals: [String: Totals] = [:]
        var sideTotals: [String: (category: String, decision: Bool, totals: Totals)] = [:]

        for msg in messages {
            if let category = Self.sideChannelCategory(purpose: msg.purpose) {
                let decision = Self.isJudgmentApi(msg.api)
                let key = "\(decision ? "decision" : "model"):\(category)"
                var entry = sideTotals[key] ?? (category: category, decision: decision, totals: Totals())
                entry.totals.requests += 1
                entry.totals.input += msg.usage.input
                entry.totals.output += msg.usage.output
                entry.totals.cacheRead += msg.usage.cacheRead
                entry.totals.cacheWrite += msg.usage.cacheWrite
                entry.totals.cost += msg.usage.cost.total
                sideTotals[key] = entry
            } else {
                var entry = agentTotals[msg.agentType] ?? Totals()
                entry.requests += 1
                entry.input += msg.usage.input
                entry.output += msg.usage.output
                entry.cacheRead += msg.usage.cacheRead
                entry.cacheWrite += msg.usage.cacheWrite
                entry.cost += msg.usage.cost.total
                agentTotals[msg.agentType] = entry
            }
        }

        let byAgentType = agentTotals.keys.sorted().compactMap { key -> OmpStatsAgentTypeStats? in
            guard let t = agentTotals[key] else { return nil }
            return OmpStatsAgentTypeStats(
                agentType: key,
                totalRequests: t.requests,
                totalInputTokens: t.input,
                totalOutputTokens: t.output,
                totalCacheReadTokens: t.cacheRead,
                totalCacheWriteTokens: t.cacheWrite,
                totalCost: t.cost
            )
        }

        let bySideChannel = sideTotals.values
            .map { item in
                OmpStatsSideChannelStats(
                    category: item.category,
                    decision: item.decision,
                    totalRequests: item.totals.requests,
                    totalInputTokens: item.totals.input,
                    totalOutputTokens: item.totals.output,
                    totalCacheReadTokens: item.totals.cacheRead,
                    totalCacheWriteTokens: item.totals.cacheWrite,
                    totalCost: item.totals.cost
                )
            }
            .sorted { $0.totalRequests > $1.totalRequests }

        return (byAgentType, bySideChannel)
    }

    private func buildModelStats(_ messages: [ParsedMessageRecord]) -> [OmpStatsModelStats] {
        struct Key: Hashable {
            let model: String
            let provider: String
        }
        var grouped: [Key: [ParsedMessageRecord]] = [:]
        for msg in messages {
            grouped[Key(model: msg.model, provider: msg.provider), default: []].append(msg)
        }
        return grouped
            .map { key, group in
                OmpStatsModelStats(model: key.model, provider: key.provider, agg: aggregateMessages(group))
            }
            .sorted { $0.totalRequests > $1.totalRequests }
    }

    private func buildFolderStats(_ messages: [ParsedMessageRecord], limit: Int = folderLimit) -> [OmpStatsFolderStats] {
        var grouped: [String: [ParsedMessageRecord]] = [:]
        for msg in messages {
            grouped[msg.folder, default: []].append(msg)
        }
        return Array(
            grouped
                .map { folder, group in
                    OmpStatsFolderStats(folder: folder, agg: aggregateMessages(group))
                }
                .sorted { $0.totalRequests > $1.totalRequests }
                .prefix(limit)
        )
    }

    private func buildTimeSeries(
        _ messages: [ParsedMessageRecord],
        bucketMs: Int64,
        daily: Bool
    ) -> [OmpStatsTimeSeriesPoint] {
        struct Bucket {
            var requests = 0
            var errors = 0
            var tokens = 0
            var cost = 0.0
        }
        var map: [Int64: Bucket] = [:]
        for msg in messages {
            let bucket = bucketTimestamp(msg.timestamp, bucketMs: bucketMs, daily: daily)
            var b = map[bucket] ?? Bucket()
            b.requests += 1
            if msg.stopReason == "error" { b.errors += 1 }
            b.tokens += msg.usage.totalTokens
            b.cost += msg.usage.cost.total
            map[bucket] = b
        }
        return map.keys.sorted().compactMap { ts in
            guard let b = map[ts] else { return nil }
            return OmpStatsTimeSeriesPoint(
                timestamp: ts,
                requests: b.requests,
                errors: b.errors,
                tokens: b.tokens,
                cost: b.cost
            )
        }
    }

    private func buildModelSeries(
        _ messages: [ParsedMessageRecord],
        bucketMs: Int64,
        daily: Bool
    ) -> [OmpStatsModelTimeSeriesPoint] {
        struct Key: Hashable {
            let bucket: Int64
            let model: String
            let provider: String
        }
        var map: [Key: Int] = [:]
        for msg in messages {
            let bucket = bucketTimestamp(msg.timestamp, bucketMs: bucketMs, daily: daily)
            map[Key(bucket: bucket, model: msg.model, provider: msg.provider), default: 0] += 1
        }
        return map
            .map { key, count in
                OmpStatsModelTimeSeriesPoint(
                    timestamp: key.bucket,
                    model: key.model,
                    provider: key.provider,
                    requests: count
                )
            }
            .sorted { ($0.timestamp, $0.model, $0.provider) < ($1.timestamp, $1.model, $1.provider) }
    }

    private func buildModelPerformanceSeries(
        _ messages: [ParsedMessageRecord],
        bucketMs: Int64,
        daily: Bool
    ) -> [OmpStatsModelPerformancePoint] {
        struct Key: Hashable {
            let bucket: Int64
            let model: String
            let provider: String
        }
        struct Bucket {
            var requests = 0
            var ttftSum = 0.0
            var ttftCount = 0
            var tpsSum = 0.0
            var tpsCount = 0
        }
        var map: [Key: Bucket] = [:]
        for msg in messages {
            let bucket = bucketTimestamp(msg.timestamp, bucketMs: bucketMs, daily: daily)
            let key = Key(bucket: bucket, model: msg.model, provider: msg.provider)
            var b = map[key] ?? Bucket()
            b.requests += 1
            if let ttft = msg.ttft {
                b.ttftSum += ttft
                b.ttftCount += 1
            }
            if let dur = msg.duration, dur > 0 {
                b.tpsSum += Double(msg.usage.output) * 1000.0 / dur
                b.tpsCount += 1
            }
            map[key] = b
        }
        return map
            .map { key, b in
                OmpStatsModelPerformancePoint(
                    timestamp: key.bucket,
                    model: key.model,
                    provider: key.provider,
                    requests: b.requests,
                    avgTtft: b.ttftCount > 0 ? b.ttftSum / Double(b.ttftCount) : nil,
                    avgTokensPerSecond: b.tpsCount > 0 ? b.tpsSum / Double(b.tpsCount) : nil
                )
            }
            .sorted { ($0.timestamp, $0.model, $0.provider) < ($1.timestamp, $1.model, $1.provider) }
    }

    private func buildCostSeries(_ messages: [ParsedMessageRecord]) -> [OmpStatsCostTimeSeriesPoint] {
        struct Key: Hashable {
            let bucket: Int64
            let model: String
            let provider: String
        }
        struct Bucket {
            var cost = 0.0
            var unpriced = 0
            var costInput = 0.0
            var costOutput = 0.0
            var costCacheRead = 0.0
            var costCacheWrite = 0.0
            var requests = 0
        }
        var map: [Key: Bucket] = [:]
        for msg in messages {
            let bucket = bucketTimestamp(msg.timestamp, bucketMs: 86_400_000, daily: true)
            let key = Key(bucket: bucket, model: msg.model, provider: msg.provider)
            var b = map[key] ?? Bucket()
            b.cost += msg.usage.cost.total
            if isUnpriced(msg) { b.unpriced += 1 }
            b.costInput += msg.usage.cost.input
            b.costOutput += msg.usage.cost.output
            b.costCacheRead += msg.usage.cost.cacheRead
            b.costCacheWrite += msg.usage.cost.cacheWrite
            b.requests += 1
            map[key] = b
        }
        return map
            .map { key, b in
                OmpStatsCostTimeSeriesPoint(
                    timestamp: key.bucket,
                    model: key.model,
                    provider: key.provider,
                    cost: b.cost,
                    unpricedRequests: b.unpriced,
                    costInput: b.costInput,
                    costOutput: b.costOutput,
                    costCacheRead: b.costCacheRead,
                    costCacheWrite: b.costCacheWrite,
                    requests: b.requests
                )
            }
            .sorted { ($0.timestamp, $0.model, $0.provider) < ($1.timestamp, $1.model, $1.provider) }
    }

    // MARK: - Public Dashboard Endpoints

    public func overviewStats(range: String?) -> OmpStatsOverview {
        let win = resolveRange(range)
        let messages = allMessages(cutoff: win.cutoff)
        let attribution = usageAttribution(for: messages)
        return OmpStatsOverview(
            overall: aggregateMessages(messages),
            byAgentType: attribution.byAgentType,
            bySideChannel: attribution.bySideChannel,
            timeSeries: buildTimeSeries(messages, bucketMs: win.bucketMs, daily: win.isDaily)
        )
    }

    public func dashboardStats(range: String?) -> OmpStatsDashboard {
        let win = resolveRange(range)
        let messages = allMessages(cutoff: win.cutoff)
        let attribution = usageAttribution(for: messages)
        return OmpStatsDashboard(
            overall: aggregateMessages(messages),
            byModel: buildModelStats(messages),
            byFolder: buildFolderStats(messages),
            byAgentType: attribution.byAgentType,
            bySideChannel: attribution.bySideChannel,
            timeSeries: buildTimeSeries(messages, bucketMs: win.bucketMs, daily: win.isDaily),
            modelSeries: buildModelSeries(messages, bucketMs: win.bucketMs, daily: win.isDaily),
            modelPerformanceSeries: buildModelPerformanceSeries(messages, bucketMs: win.bucketMs, daily: win.isDaily),
            costSeries: buildCostSeries(messages)
        )
    }

    public func modelDashboardStats(range: String?) -> OmpStatsModelDashboard {
        let win = resolveRange(range)
        let messages = allMessages(cutoff: win.cutoff)
        return OmpStatsModelDashboard(
            byModel: buildModelStats(messages),
            modelSeries: buildModelSeries(messages, bucketMs: win.bucketMs, daily: win.isDaily),
            modelPerformanceSeries: buildModelPerformanceSeries(messages, bucketMs: win.bucketMs, daily: win.isDaily)
        )
    }

    public func modelStats(range: String?) -> [OmpStatsModelStats] {
        let win = resolveRange(range)
        return buildModelStats(allMessages(cutoff: win.cutoff))
    }

    public func costDashboardStats(range: String?) -> OmpStatsCostDashboard {
        let win = resolveRange(range)
        return OmpStatsCostDashboard(costSeries: buildCostSeries(allMessages(cutoff: win.cutoff)))
    }

    public func folderStats(range: String?) -> [OmpStatsFolderStats] {
        let win = resolveRange(range)
        return buildFolderStats(allMessages(cutoff: win.cutoff))
    }

    public func timeSeries(range: String?) -> [OmpStatsTimeSeriesPoint] {
        let win = resolveRange(range)
        return buildTimeSeries(allMessages(cutoff: win.cutoff), bucketMs: win.bucketMs, daily: win.isDaily)
    }

    public func providerDashboardStats(range: String?) -> OmpStatsProviderDashboard {
        let win = resolveRange(range)
        let messages = allMessages(cutoff: win.cutoff)

        struct ProviderAcc {
            var requests = 0
            var failed = 0
            var models = Set<String>()
            var input = 0
            var output = 0
            var cacheRead = 0
            var cacheWrite = 0
            var cost = 0.0
            var unpriced = 0
            var premium = 0.0
            var aiuNano = 0.0
            var hasAiu = false
            var tpsSum = 0.0
            var tpsCount = 0
        }

        var byProvider: [String: ProviderAcc] = [:]
        struct HourKey: Hashable {
            let provider: String
            let hour: Int
        }
        struct HourAcc {
            var totalTokens = 0
            var outputTokens = 0
            var requests = 0
        }
        var hourlyMap: [HourKey: HourAcc] = [:]

        struct SeriesKey: Hashable {
            let bucket: Int64
            let provider: String
        }
        struct SeriesAcc {
            var totalTokens = 0
            var cost = 0.0
            var unpriced = 0
            var requests = 0
        }
        var seriesMap: [SeriesKey: SeriesAcc] = [:]

        for msg in messages {
            var pAcc = byProvider[msg.provider] ?? ProviderAcc()
            pAcc.requests += 1
            if msg.stopReason == "error" { pAcc.failed += 1 }
            pAcc.models.insert(msg.model)
            pAcc.input += msg.usage.input
            pAcc.output += msg.usage.output
            pAcc.cacheRead += msg.usage.cacheRead
            pAcc.cacheWrite += msg.usage.cacheWrite
            pAcc.cost += msg.usage.cost.total
            if isUnpriced(msg) { pAcc.unpriced += 1 }
            pAcc.premium += msg.usage.premiumRequests
            if let nano = msg.usage.aiu?.nano {
                pAcc.aiuNano += nano
                pAcc.hasAiu = true
            }
            if let dur = msg.duration, dur > 0 {
                pAcc.tpsSum += Double(msg.usage.output) * 1000.0 / dur
                pAcc.tpsCount += 1
            }
            byProvider[msg.provider] = pAcc

            let convTokens = msg.usage.input + msg.usage.output + msg.usage.cacheRead + msg.usage.cacheWrite
            let hour = Calendar.current.component(.hour, from: Date(timeIntervalSince1970: Double(msg.timestamp) / 1000.0))
            var hAcc = hourlyMap[HourKey(provider: msg.provider, hour: hour)] ?? HourAcc()
            hAcc.totalTokens += convTokens
            hAcc.outputTokens += msg.usage.output
            hAcc.requests += 1
            hourlyMap[HourKey(provider: msg.provider, hour: hour)] = hAcc

            let bucket = bucketTimestamp(msg.timestamp, bucketMs: win.bucketMs, daily: win.isDaily)
            var sAcc = seriesMap[SeriesKey(bucket: bucket, provider: msg.provider)] ?? SeriesAcc()
            sAcc.totalTokens += convTokens
            sAcc.cost += msg.usage.cost.total
            if isUnpriced(msg) { sAcc.unpriced += 1 }
            sAcc.requests += 1
            seriesMap[SeriesKey(bucket: bucket, provider: msg.provider)] = sAcc
        }

        let providers = byProvider
            .map { provider, acc in
                let totalTokens = acc.input + acc.output + acc.cacheRead + acc.cacheWrite
                return OmpStatsProviderAggregate(
                    provider: provider,
                    totalRequests: acc.requests,
                    failedRequests: acc.failed,
                    models: acc.models.count,
                    totalInputTokens: acc.input,
                    totalOutputTokens: acc.output,
                    totalCacheReadTokens: acc.cacheRead,
                    totalCacheWriteTokens: acc.cacheWrite,
                    totalTokens: totalTokens,
                    totalCost: acc.cost,
                    unpricedRequests: acc.unpriced,
                    totalPremiumRequests: acc.premium,
                    totalAiuNano: acc.hasAiu ? acc.aiuNano : nil,
                    avgTokensPerSecond: acc.tpsCount > 0 ? acc.tpsSum / Double(acc.tpsCount) : nil
                )
            }
            .sorted { $0.totalTokens > $1.totalTokens }

        var hourly: [OmpStatsProviderHourlyPoint] = []
        for provider in byProvider.keys.sorted() {
            for hour in 0..<24 {
                let hAcc = hourlyMap[HourKey(provider: provider, hour: hour)] ?? HourAcc()
                hourly.append(OmpStatsProviderHourlyPoint(
                    provider: provider,
                    hour: hour,
                    totalTokens: hAcc.totalTokens,
                    outputTokens: hAcc.outputTokens,
                    requests: hAcc.requests
                ))
            }
        }

        let series = seriesMap
            .map { key, acc in
                OmpStatsProviderTimeSeriesPoint(
                    timestamp: key.bucket,
                    provider: key.provider,
                    totalTokens: acc.totalTokens,
                    cost: acc.cost,
                    unpricedRequests: acc.unpriced,
                    requests: acc.requests
                )
            }
            .sorted { ($0.timestamp, $0.provider) < ($1.timestamp, $1.provider) }

        return OmpStatsProviderDashboard(providers: providers, hourly: hourly, series: series)
    }

    public func toolDashboardStats(range: String?) -> OmpStatsToolDashboard {
        let win = resolveRange(range)
        let messages = allMessages(cutoff: win.cutoff)
        let toolCalls = allToolCalls(cutoff: win.cutoff)

        struct MsgKey: Hashable {
            let sessionFile: String
            let entryId: String
        }
        var msgLookup: [MsgKey: ParsedMessageRecord] = [:]
        for msg in messages {
            msgLookup[MsgKey(sessionFile: msg.sessionFile, entryId: msg.entryId)] = msg
        }

        struct ToolAcc {
            var calls = 0
            var errors = 0
            var argsChars = 0
            var resultChars = 0
            var totalTokensShare = 0.0
            var outputTokensShare = 0.0
            var costShare = 0.0
            var unpricedShare = 0.0
            var lastUsed: Int64 = 0
        }
        struct ToolModelKey: Hashable {
            let tool: String
            let model: String
            let provider: String
        }
        struct SeriesKey: Hashable {
            let bucket: Int64
            let tool: String
        }

        var byToolMap: [String: ToolAcc] = [:]
        var byToolModelMap: [ToolModelKey: ToolAcc] = [:]
        var seriesMap: [SeriesKey: (calls: Int, errors: Int)] = [:]

        for call in toolCalls {
            let msg = msgLookup[MsgKey(sessionFile: call.sessionFile, entryId: call.entryId)]
            let divisor = Double(max(1, call.callsInTurn))
            let tokShare = Double(msg?.usage.totalTokens ?? 0) / divisor
            let outShare = Double(msg?.usage.output ?? 0) / divisor
            let costShare = (msg?.usage.cost.total ?? 0.0) / divisor
            let unpricedShare = (msg.map(isUnpriced) ?? false ? 1.0 : 0.0) / divisor

            func update(_ acc: inout ToolAcc) {
                acc.calls += 1
                if call.isError { acc.errors += 1 }
                acc.argsChars += call.argsChars
                acc.resultChars += call.resultChars
                acc.totalTokensShare += tokShare
                acc.outputTokensShare += outShare
                acc.costShare += costShare
                acc.unpricedShare += unpricedShare
                if call.timestamp > acc.lastUsed { acc.lastUsed = call.timestamp }
            }

            var tAcc = byToolMap[call.toolName] ?? ToolAcc()
            update(&tAcc)
            byToolMap[call.toolName] = tAcc

            let tmKey = ToolModelKey(tool: call.toolName, model: call.model, provider: call.provider)
            var tmAcc = byToolModelMap[tmKey] ?? ToolAcc()
            update(&tmAcc)
            byToolModelMap[tmKey] = tmAcc

            let bucket = bucketTimestamp(call.timestamp, bucketMs: win.bucketMs, daily: win.isDaily)
            var sAcc = seriesMap[SeriesKey(bucket: bucket, tool: call.toolName)] ?? (0, 0)
            sAcc.calls += 1
            if call.isError { sAcc.errors += 1 }
            seriesMap[SeriesKey(bucket: bucket, tool: call.toolName)] = sAcc
        }

        let byTool = byToolMap
            .map { tool, acc in
                OmpStatsToolUsage(
                    tool: tool,
                    calls: acc.calls,
                    errors: acc.errors,
                    argsChars: acc.argsChars,
                    resultChars: acc.resultChars,
                    totalTokensShare: acc.totalTokensShare,
                    outputTokensShare: acc.outputTokensShare,
                    costShare: acc.costShare,
                    unpricedRequestsShare: acc.unpricedShare,
                    lastUsed: acc.lastUsed
                )
            }
            .sorted { ($0.calls, $1.tool) > ($1.calls, $0.tool) }

        let byToolModel = byToolModelMap
            .map { key, acc in
                OmpStatsToolModelUsage(
                    tool: key.tool,
                    model: key.model,
                    provider: key.provider,
                    calls: acc.calls,
                    errors: acc.errors,
                    argsChars: acc.argsChars,
                    resultChars: acc.resultChars,
                    totalTokensShare: acc.totalTokensShare,
                    outputTokensShare: acc.outputTokensShare,
                    costShare: acc.costShare,
                    unpricedRequestsShare: acc.unpricedShare,
                    lastUsed: acc.lastUsed
                )
            }
            .sorted {
                if $0.calls != $1.calls { return $0.calls > $1.calls }
                return ($0.tool, $0.model, $0.provider) < ($1.tool, $1.model, $1.provider)
            }

        let series = seriesMap
            .map { key, val in
                OmpStatsToolTimeSeriesPoint(
                    timestamp: key.bucket,
                    tool: key.tool,
                    calls: val.calls,
                    errors: val.errors
                )
            }
            .sorted { ($0.timestamp, $0.tool) < ($1.timestamp, $1.tool) }

        return OmpStatsToolDashboard(byTool: byTool, byToolModel: byToolModel, series: series)
    }

    public func recentRequests(limit: Int = 100) -> [OmpStatsMessageStats] {
        let messages = allMessages(cutoff: nil)
            .sorted { $0.timestamp > $1.timestamp }
            .prefix(max(0, limit))
        return messages.map(toPublicMessageStats)
    }

    public func recentErrors(range: String?, limit: Int = 100) -> [OmpStatsMessageStats] {
        let win = resolveRange(range)
        let messages = allMessages(cutoff: win.cutoff)
            .filter { $0.stopReason == "error" }
            .sorted { $0.timestamp > $1.timestamp }
            .prefix(max(0, limit))
        return messages.map(toPublicMessageStats)
    }

    public func requestDetailsJSON(id: Int) -> Data? {
        ensureSynced()
        var found: ParsedMessageRecord?
        for entry in cache.values {
            if let match = entry.parsed.messages.first(where: { $0.assignedId == id }) {
                found = match
                break
            }
        }
        guard let msg = found else { return nil }
        guard let rawEntry = readEntryObject(filePath: msg.sessionFile, entryId: msg.entryId) else {
            return nil
        }

        let outputValue: Any
        if let type = rawEntry["type"] as? String, type == "model_usage" {
            if let completion = rawEntry["completion"] as? [String: Any], let reply = completion["reply"] as? String {
                outputValue = reply
            } else if let judgment = rawEntry["judgment"] as? [String: Any], let answers = judgment["answers"] as? [String: Any] {
                outputValue = answers
            } else {
                outputValue = NSNull()
            }
        } else if let messageObj = rawEntry["message"] {
            outputValue = messageObj
        } else {
            outputValue = NSNull()
        }

        let publicStats = toPublicMessageStats(msg)
        guard let encodedStats = try? JSONEncoder().encode(publicStats),
              var dict = (try? JSONSerialization.jsonObject(with: encodedStats)) as? [String: Any]
        else {
            return nil
        }
        dict["messages"] = [rawEntry]
        dict["output"] = outputValue
        return try? JSONSerialization.data(withJSONObject: dict)
    }

    public func frustrationDashboardStats(range: String?) -> OmpStatsFrustrationDashboard {
        ensureSynced()
        let win = resolveRange(range)
        var userMsgs: [ParsedUserMessageRecord] = []
        for entry in cache.values {
            for u in entry.parsed.userMessages where u.proseNonEmpty {
                if let cutoff = win.cutoff, u.timestamp < cutoff { continue }
                userMsgs.append(u)
            }
        }

        var totalMessages = 0
        var totalAnnoyed = 0
        var totalAtAssistant = 0
        var totalAngry = 0

        struct ModelAgg {
            var model: String
            var firstSeen: Int64 = Int64.max
            var messages = 0
            var annoyed = 0
            var atAssistant = 0
            var angry = 0
        }
        var byModelMap: [String: ModelAgg] = [:]

        for u in userMsgs {
            let isAnnoyed = (u.yelling + u.profanity + u.anguish + u.negation + u.repetition + u.blame) > 0
            let isAtAssistant = (u.negation + u.repetition + u.blame) > 0
            let isAngry = isAtAssistant && (u.profanity > 0 || u.yelling > 0)

            totalMessages += 1
            if isAnnoyed { totalAnnoyed += 1 }
            if isAtAssistant { totalAtAssistant += 1 }
            if isAngry { totalAngry += 1 }

            if let model = u.model {
                var agg = byModelMap[model] ?? ModelAgg(model: model)
                agg.messages += 1
                if isAnnoyed { agg.annoyed += 1 }
                if isAtAssistant { agg.atAssistant += 1 }
                if isAngry { agg.angry += 1 }
                if u.timestamp < agg.firstSeen { agg.firstSeen = u.timestamp }
                byModelMap[model] = agg
            }
        }

        let byModel = byModelMap.values
            .sorted { $0.firstSeen < $1.firstSeen }
            .map { agg in
                OmpStatsFrustrationModelStats(
                    key: agg.model,
                    label: agg.model,
                    modelClass: "unknown",
                    family: nil,
                    revision: nil,
                    models: [agg.model],
                    firstSeen: agg.firstSeen == Int64.max ? 0 : agg.firstSeen,
                    messages: agg.messages,
                    judged: 0,
                    annoyed: agg.annoyed,
                    atAssistant: agg.atAssistant,
                    angry: agg.angry
                )
            }

        return OmpStatsFrustrationDashboard(
            overall: OmpStatsFrustrationCounts(
                messages: totalMessages,
                judged: 0,
                annoyed: totalAnnoyed,
                atAssistant: totalAtAssistant,
                angry: totalAngry
            ),
            byModel: byModel,
            judgeAvailable: false,
            job: .idle
        )
    }

    public func gainDashboardStats(range: String?, project: String?) -> OmpStatsGainDashboard {
        ensureSynced()
        let win = resolveRange(range)
        let effectiveProject = project?.trimmingCharacters(in: .whitespacesAndNewlines)
        let projectFilter = (effectiveProject?.isEmpty == false) ? effectiveProject : nil

        var allCompactions: [ParsedCompactionRecord] = []
        var projectSet = Set<String>()
        for entry in cache.values {
            for c in entry.parsed.compactions {
                if let cutoff = win.cutoff, c.timestamp < cutoff { continue }
                projectSet.insert(c.folder)
                allCompactions.append(c)
            }
        }

        let filtered = allCompactions.filter { rec in
            guard let projectFilter else { return true }
            return Self.matchesProject(rec.folder, project: projectFilter)
        }

        var compactionSavedTokens = 0
        var compactionOriginalBytes = 0
        var compactionHits = 0
        var timeMap: [String: Int] = [:]

        for rec in filtered {
            let saved = max(0, rec.tokensBefore - rec.tokensAfter)
            compactionSavedTokens += saved
            compactionOriginalBytes += rec.tokensBefore * 4
            compactionHits += 1
            let day = localDateString(rec.timestamp)
            timeMap[day, default: 0] += saved
        }

        let compactionSavedBytes = compactionSavedTokens * 4
        let compactionOutputBytes = max(0, compactionOriginalBytes - compactionSavedBytes)
        let reduction: Double? = compactionOriginalBytes > 0
            ? Double(compactionSavedBytes) / Double(compactionOriginalBytes)
            : nil

        let compactionTotals = OmpStatsGainSourceTotals(
            savedTokens: compactionSavedTokens,
            savedBytes: compactionSavedBytes,
            hits: compactionHits,
            outputBytes: compactionOutputBytes,
            originalBytes: compactionOriginalBytes,
            reductionPercent: reduction
        )
        let snapcompactTotals = OmpStatsGainSourceTotals(
            savedTokens: 0,
            savedBytes: 0,
            hits: 0,
            outputBytes: 0,
            originalBytes: 0,
            reductionPercent: nil
        )

        let series = timeMap.keys.sorted().compactMap { day -> OmpStatsGainTimeSeriesPoint? in
            guard let val = timeMap[day] else { return nil }
            return OmpStatsGainTimeSeriesPoint(date: day, snapcompact: 0, compaction: val, total: val)
        }

        return OmpStatsGainDashboard(
            overall: compactionTotals,
            bySource: OmpStatsGainBySource(snapcompact: snapcompactTotals, compaction: compactionTotals),
            timeSeries: series,
            project: projectFilter,
            projects: projectSet.sorted()
        )
    }

    public func sessionSummaries(limit: Int = 100, query: String? = nil) -> [OmpStatsSessionSummary] {
        ensureSynced()
        let rootPrefix = resolvedSessionsRootPath.hasSuffix("/")
            ? resolvedSessionsRootPath
            : resolvedSessionsRootPath + "/"

        struct Fold {
            let file: String
            var folder: String
            var title: String?
            var startedAt: Int64
            var endedAt: Int64
            var requests: Int = 0
            var toolCalls: Int = 0
            var subagents: Int = 0
            var totalTokens: Int = 0
            var costTotal: Double = 0
            var unpricedRequests: Int = 0
            var models: Set<String> = []
        }

        var byRoot: [String: Fold] = [:]

        for entry in cache.values {
            let parsed = entry.parsed
            guard parsed.filePath.hasPrefix(rootPrefix) else { continue }
            let rel = String(parsed.filePath.dropFirst(rootPrefix.count))
            let segments = rel.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard segments.count >= 2 else { continue }
            let isChild = segments.count > 2
            let rootFile: String
            if isChild {
                rootFile = rootPrefix + segments[0] + "/" + segments[1] + ".jsonl"
            } else {
                rootFile = parsed.filePath
            }

            var fold = byRoot[rootFile] ?? Fold(
                file: rootFile,
                folder: Self.extractFolderFromRelativeSegments(segments),
                title: nil,
                startedAt: parsed.startedAt,
                endedAt: parsed.endedAt
            )

            if !isChild {
                fold.title = parsed.title
                if let cwd = parsed.cwd, !cwd.isEmpty {
                    fold.folder = cwd
                }
            }
            fold.requests += parsed.conversationRequestCount
            fold.toolCalls += parsed.toolCalls.count
            if isChild { fold.subagents += 1 }
            if parsed.startedAt > 0 && (fold.startedAt == 0 || parsed.startedAt < fold.startedAt) {
                fold.startedAt = parsed.startedAt
            }
            if parsed.endedAt > fold.endedAt {
                fold.endedAt = parsed.endedAt
            }
            fold.totalTokens += parsed.totalTokensSum
            fold.costTotal += parsed.totalCostSum
            fold.unpricedRequests += parsed.unpricedCount
            fold.models.formUnion(parsed.models)
            byRoot[rootFile] = fold
        }

        var summaries = byRoot.values
            .map { fold in
                OmpStatsSessionSummary(
                    file: fold.file,
                    folder: fold.folder,
                    title: fold.title,
                    startedAt: fold.startedAt,
                    endedAt: fold.endedAt,
                    requests: fold.requests,
                    toolCalls: fold.toolCalls,
                    subagents: fold.subagents,
                    totalTokens: fold.totalTokens,
                    costTotal: fold.costTotal,
                    unpricedRequests: fold.unpricedRequests,
                    models: fold.models.sorted()
                )
            }
            .sorted { $0.endedAt > $1.endedAt }

        if let q = query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            let needle = q.lowercased()
            summaries = summaries.filter { row in
                (row.title ?? "").lowercased().contains(needle) ||
                row.folder.lowercased().contains(needle) ||
                URL(fileURLWithPath: row.file).lastPathComponent.lowercased().contains(needle)
            }
        }

        return Array(summaries.prefix(max(0, min(limit, Self.listFoldLimit))))
    }

    // MARK: - Trace & Entry Endpoints (Strict Containment + ETag)

    public func traceETag(for fileParam: String) throws -> String {
        let resolved = try resolveContainedSessionPath(fileParam)
        let fp = try readTraceFingerprint(resolved)
        return "\"\(Self.traceEtagVersion):\(traceEtagKey(fp))\""
    }

    public func buildSessionTrace(fileParam: String) throws -> (trace: OmpStatsSessionTrace, etagHeader: String) {
        let resolved = try resolveContainedSessionPath(fileParam)
        let fp = try readTraceFingerprint(resolved)
        var tracks: [OmpStatsTraceTrack] = []
        var scans: [TrackScan] = []
        var visited = Set<String>()

        guard let rootScan = try buildTrackTree(
            filePath: resolved,
            trackId: "main",
            parentTrackId: nil,
            depth: 0,
            visited: &visited,
            tracks: &tracks,
            scans: &scans
        ) else {
            throw OmpStatsTraceError.notFound("Session not found: \(fileParam)")
        }

        let etagValue = traceEtagKey(fp)
        let trace = assembleSessionTrace(
            rootScan: rootScan,
            tracks: tracks,
            scans: scans,
            rootMtimeMs: fp.rootMtimeMs,
            etag: etagValue
        )
        return (trace, "\"\(Self.traceEtagVersion):\(etagValue)\"")
    }

    public func sessionEntryJSON(fileParam: String, entryId: String) throws -> Data? {
        let resolved = try resolveContainedSessionPath(fileParam)
        guard FileManager.default.fileExists(atPath: resolved) else {
            return nil
        }
        guard let rawEntry = readEntryObject(filePath: resolved, entryId: entryId) else {
            return nil
        }
        return try JSONSerialization.data(withJSONObject: ["entry": rawEntry])
    }

    /// Strict path containment check inside `resolvedSessionsRootPath`.
    /// Rejects NUL bytes, traversal (`..`), symlinks escaping `sessionsDirectory`, and non-`.jsonl` paths with `.invalidPath`.
    private func resolveContainedSessionPath(_ fileParam: String) throws -> String {
        if fileParam.isEmpty || fileParam.contains("\0") {
            throw OmpStatsTraceError.invalidPath("Invalid session path")
        }

        let rootPrefix = resolvedSessionsRootPath.hasSuffix("/")
            ? resolvedSessionsRootPath
            : resolvedSessionsRootPath + "/"

        let candidateURL: URL
        if fileParam.hasPrefix("/") {
            candidateURL = URL(fileURLWithPath: fileParam)
        } else {
            // Relative paths are checked relative to sessionsDirectory, or rejected if escaping via `..`.
            candidateURL = URL(fileURLWithPath: resolvedSessionsRootPath, isDirectory: true)
                .appendingPathComponent(fileParam)
        }

        let standardizedPath = candidateURL.standardizedFileURL.path
        guard standardizedPath.hasPrefix(rootPrefix) else {
            throw OmpStatsTraceError.invalidPath("Path is outside the sessions directory")
        }
        guard standardizedPath.hasSuffix(".jsonl") else {
            throw OmpStatsTraceError.invalidPath("Not a session transcript (.jsonl required)")
        }

        // Verify symlink containment on every existing path component / target.
        let resolvedPath = candidateURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedPath.hasPrefix(rootPrefix), resolvedPath.hasSuffix(".jsonl") else {
            throw OmpStatsTraceError.invalidPath("Resolved path escapes sessions directory")
        }

        // Also guard against dangling symlinks whose destination points outside sessionsDir.
        if let linkDest = try? FileManager.default.destinationOfSymbolicLink(atPath: standardizedPath) {
            let parentDir = URL(fileURLWithPath: standardizedPath).deletingLastPathComponent()
            let targetURL = linkDest.hasPrefix("/")
                ? URL(fileURLWithPath: linkDest)
                : parentDir.appendingPathComponent(linkDest)
            let resolvedTarget = targetURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedTarget.hasPrefix(rootPrefix) else {
                throw OmpStatsTraceError.invalidPath("Symlink destination escapes sessions directory")
            }
        }

        guard FileManager.default.fileExists(atPath: resolvedPath) else {
            throw OmpStatsTraceError.notFound("Session not found")
        }

        return resolvedPath
    }

    // MARK: - Trace Fingerprinting & Building

    private struct TraceFingerprint {
        let rootMtimeMs: Int64
        let rootSize: UInt64
        let childFingerprint: String
    }

    private func readTraceFingerprint(_ resolved: String) throws -> TraceFingerprint {
        let attrs = try FileManager.default.attributesOfItem(atPath: resolved)
        let modDate = (attrs[.modificationDate] as? Date) ?? Date(timeIntervalSince1970: 0)
        let mtimeMs = Int64((modDate.timeIntervalSince1970 * 1000.0).rounded())
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let childFp = childTranscriptsFingerprint(rootFile: resolved, depth: 0)
        return TraceFingerprint(rootMtimeMs: mtimeMs, rootSize: size, childFingerprint: childFp)
    }

    private func resolvedPathIfContained(_ candidatePath: String) -> String? {
        let rootPrefix = resolvedSessionsRootPath.hasSuffix("/")
            ? resolvedSessionsRootPath
            : resolvedSessionsRootPath + "/"
        let resolved = URL(fileURLWithPath: candidatePath).resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved.hasPrefix(rootPrefix) else { return nil }
        return resolved
    }

    private func childTranscriptsFingerprint(rootFile: String, depth: Int) -> String {
        guard depth <= Self.maxTrackDepth,
              let stem = resolvedPathIfContained(transcriptStem(rootFile)),
              let names = try? FileManager.default.contentsOfDirectory(atPath: stem)
        else {
            return ""
        }
        let containedChildren: [(name: String, path: String)] = names
            .filter { $0.hasSuffix(".jsonl") }
            .sorted()
            .compactMap { name in
                let rawChildPath = (stem as NSString).appendingPathComponent(name)
                guard let resolvedChild = resolvedPathIfContained(rawChildPath) else { return nil }
                return (name, resolvedChild)
            }
        var parts = ["n=\(containedChildren.count)"]
        for child in containedChildren {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: child.path),
               let modDate = attrs[.modificationDate] as? Date
            {
                let mtimeMs = Int64((modDate.timeIntervalSince1970 * 1000.0).rounded())
                let nested = childTranscriptsFingerprint(rootFile: child.path, depth: depth + 1)
                if nested.isEmpty {
                    parts.append("\(child.name)@\(mtimeMs)")
                } else {
                    parts.append("\(child.name)@\(mtimeMs),\(child.name)/{\(nested)}")
                }
            } else {
                parts.append("\(child.name)@gone")
            }
        }
        return parts.joined(separator: ",")
    }

    private func traceEtagKey(_ fp: TraceFingerprint) -> String {
        let digest = SHA256.hash(data: Data(fp.childFingerprint.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(fp.rootMtimeMs):\(fp.rootSize):\(hex)"
    }

    private struct TaskResultFact {
        let childId: String
        let agent: String?
        let task: String?
        let durationMs: Int64?
        let resultEntryId: String
        let toolSpanEnd: Int64
    }

    private struct TrackScan {
        var track: OmpStatsTraceTrack
        let taskResults: [TaskResultFact]
        let requests: Int
        let toolCalls: Int
        let unpricedRequests: Int
        let cwd: String?
        let title: String?
        let headerTs: Int64?
        let firstActivity: Int64?
        let lastActivity: Int64?
    }

    private func transcriptStem(_ file: String) -> String {
        if file.hasSuffix(".jsonl") {
            return String(file.dropLast(6))
        }
        return file
    }

    private func buildTrackTree(
        filePath: String,
        trackId: String,
        parentTrackId: String?,
        depth: Int,
        visited: inout Set<String>,
        tracks: inout [OmpStatsTraceTrack],
        scans: inout [TrackScan]
    ) throws -> TrackScan? {
        guard let resolvedFilePath = resolvedPathIfContained(filePath),
              !visited.contains(resolvedFilePath)
        else { return nil }
        visited.insert(resolvedFilePath)

        guard FileManager.default.fileExists(atPath: resolvedFilePath),
              let data = try? Data(contentsOf: URL(fileURLWithPath: resolvedFilePath))
        else {
            return nil
        }

        let entries = parseRawEntries(from: data)
        let scan = scanTranscript(entries: entries, trackId: trackId, parentTrackId: parentTrackId, filePath: resolvedFilePath)
        let trackIndex = tracks.count
        let scanIndex = scans.count
        tracks.append(scan.track)
        scans.append(scan)

        var childrenById: [String: TrackScan] = [:]
        if depth < Self.maxTrackDepth,
           let artifactsDir = resolvedPathIfContained(transcriptStem(resolvedFilePath)),
           let names = try? FileManager.default.contentsOfDirectory(atPath: artifactsDir)
        {
            for name in names.sorted() where name.hasSuffix(".jsonl") {
                let rawChildPath = (artifactsDir as NSString).appendingPathComponent(name)
                guard let childPath = resolvedPathIfContained(rawChildPath) else { continue }
                let stem = String(name.dropLast(6))
                let childTrackId = trackId == "main" ? stem : "\(trackId)/\(stem)"
                if var childScan = try buildTrackTree(
                    filePath: childPath,
                    trackId: childTrackId,
                    parentTrackId: trackId,
                    depth: depth + 1,
                    visited: &visited,
                        tracks: &tracks,
                        scans: &scans
                    ) {
                        let isAdvisor = stem == "__advisor" || stem.hasPrefix("__advisor.")
                        let label = isAdvisor
                            ? "Advisor"
                            : Self.headText("\(childScan.track.agent ?? "agent") \(stem)", max: Self.labelMax)
                        childScan.track = OmpStatsTraceTrack(
                            id: childScan.track.id,
                            parentId: childScan.track.parentId,
                            label: label,
                            agent: childScan.track.agent,
                            model: childScan.track.model,
                            file: childScan.track.file,
                            spans: childScan.track.spans,
                            markers: childScan.track.markers
                        )
                        if let idx = tracks.firstIndex(where: { $0.id == childTrackId }) {
                            tracks[idx] = childScan.track
                        }
                    if let sIdx = scans.firstIndex(where: { $0.track.id == childTrackId }) {
                        scans[sIdx] = childScan
                    }
                    childrenById[stem] = childScan
                }
            }
        }

        let linkedTrack = linkChildTracks(scan: scans[scanIndex], childrenById: childrenById)
        tracks[trackIndex] = linkedTrack
        scans[scanIndex].track = linkedTrack
        return scans[scanIndex]
    }

    private func scanTranscript(
        entries: [[String: Any]],
        trackId: String,
        parentTrackId: String?,
        filePath: String
    ) -> TrackScan {
        let chain = activeChain(entries)
        var spans: [OmpStatsTraceSpan] = []
        var markers: [OmpStatsTraceMarker] = []

        struct PendingTool {
            let callId: String
            let name: String
            let argsPreview: String?
            let assistantEntryId: String
            let modelEnd: Int64
        }
        var pendingTools: [PendingTool] = []
        var toolStarts: [String: (start: Int64, detail: String?)] = [:]
        var toolResults: [String: (end: Int64, isError: Bool, entryId: String?, toolName: String)] = [:]
        var turns: [(time: Int64, label: String, entryId: String?)] = []
        var taskResults: [TaskResultFact] = []
        var sessionExit: (recordedAt: Int64, pendingIds: Set<String>)?

        var cwd: String?
        var headerTitle: String?
        var headerTs: Int64?
        var slotTitle: String?
        var initAgent: String?
        var initModel: String?
        var firstAssistantModel: String?
        var requests = 0
        var unpricedRequests = 0
        var lastChainTs: Int64 = 0

        for raw in entries {
            let type = raw["type"] as? String
            if type == "title", let title = raw["title"] as? String {
                slotTitle = title
            } else if type == "session" {
                if let c = raw["cwd"] as? String { cwd = c }
                if let t = raw["title"] as? String { headerTitle = t }
                if let tsStr = raw["timestamp"] as? String { headerTs = Self.parseISOTimestampMs(tsStr) }
            } else if type == "session_init" {
                if let a = raw["agent"] as? String { initAgent = a }
                if let m = raw["resolvedModel"] as? String { initModel = m }
            }
        }

        for entry in chain {
            let type = entry["type"] as? String
            let entryId = entry["id"] as? String
            let envelopeTs = (entry["timestamp"] as? String).flatMap(Self.parseISOTimestampMs)
            if let envelopeTs, envelopeTs > lastChainTs { lastChainTs = envelopeTs }

            if type == "custom" {
                let customType = entry["customType"] as? String
                let data = entry["data"] as? [String: Any] ?? [:]
                if customType == "tool_execution_start", let callId = data["toolCallId"] as? String {
                    let start = (data["startedAt"] as? String).flatMap(Self.parseISOTimestampMs) ?? envelopeTs
                    if let start {
                        toolStarts[callId] = (start: start, detail: Self.toolStartDetail(data))
                    }
                } else if customType == "session_exit" {
                    let recordedAt = (data["recordedAt"] as? String).flatMap(Self.parseISOTimestampMs) ?? envelopeTs
                    var pendingIds = Set<String>()
                    if let arr = data["pendingToolCalls"] as? [[String: Any]] {
                        for p in arr {
                            if let tid = p["toolCallId"] as? String { pendingIds.insert(tid) }
                        }
                    }
                    if let recordedAt {
                        sessionExit = (recordedAt, pendingIds)
                        let kindLabel = (data["kind"] as? String) ?? "exit"
                        markers.append(OmpStatsTraceMarker(time: recordedAt, kind: "session_exit", label: kindLabel))
                    }
                }
                continue
            }

            if type == "compaction", let envelopeTs {
                let before = Self.compactTokens(entry["tokensBefore"])
                let after = Self.compactTokens(entry["tokensAfter"])
                markers.append(OmpStatsTraceMarker(time: envelopeTs, kind: "compaction", label: "compaction \(before)→\(after)"))
                continue
            }
            if type == "model_change", let envelopeTs {
                let label = (entry["model"] as? String) ?? "model change"
                markers.append(OmpStatsTraceMarker(time: envelopeTs, kind: "model_change", label: label))
                continue
            }
            if type == "mode_change", let envelopeTs {
                let label = (entry["mode"] as? String) ?? "mode change"
                markers.append(OmpStatsTraceMarker(time: envelopeTs, kind: "mode_change", label: label))
                continue
            }
            if type == "reset_boundary", let envelopeTs {
                markers.append(OmpStatsTraceMarker(time: envelopeTs, kind: "reset", label: "reset"))
                continue
            }

            guard type == "message", let msg = entry["message"] as? [String: Any],
                  let role = msg["role"] as? String
            else { continue }

            if role == "assistant" {
                requests += 1
                let usageObj = msg["usage"] as? [String: Any]
                let totalTokens = Self.resolveUsageTotal(usageObj)
                let costObj = usageObj?["cost"] as? [String: Any]
                let costTotal = Self.finiteDouble(costObj?["total"])
                let provider = (msg["provider"] as? String) ?? ""
                if totalTokens > 0 && (costTotal ?? 0) == 0 && (provider == "xai-oauth" || costObj == nil) {
                    unpricedRequests += 1
                }

                let duration = Self.finiteDouble(msg["duration"]) ?? Self.finiteDouble(usageObj?["durationMs"])
                let ttft = Self.finiteDouble(msg["ttft"]) ?? Self.finiteDouble(usageObj?["ttftMs"])

                var start = Self.finiteInt64(msg["timestamp"])
                var end = Self.finiteInt64(msg["completedAt"])
                    ?? (start != nil && duration != nil ? start! + Int64(duration!.rounded()) : nil)
                if start == nil {
                    guard let fallbackEnd = end ?? envelopeTs else { continue }
                    end = fallbackEnd
                    start = fallbackEnd - Int64((duration ?? 0).rounded())
                }
                let finalStart = start!
                let finalEnd = max(finalStart, end ?? envelopeTs ?? finalStart)
                let model = msg["model"] as? String
                if firstAssistantModel == nil, let model { firstAssistantModel = model }

                let stopReason = msg["stopReason"] as? String
                let errorMessage = msg["errorMessage"] as? String
                let isErr = (stopReason == "error" || (errorMessage != nil && !errorMessage!.isEmpty))

                spans.append(OmpStatsTraceSpan(
                    id: "\(trackId):\(entryId ?? "msg")",
                    kind: "model",
                    start: finalStart,
                    end: finalEnd,
                    label: Self.headText(model ?? "model", max: Self.labelMax),
                    detail: Self.contentHead(msg["content"], max: Self.detailMax),
                    entryId: entryId,
                    toolCallId: nil,
                    model: model,
                    tokens: totalTokens > 0 ? totalTokens : nil,
                    cost: costTotal,
                    ttft: ttft,
                    isError: isErr ? true : nil,
                    unterminated: nil,
                    childTrackId: nil
                ))

                if let contentBlocks = msg["content"] as? [[String: Any]] {
                    for block in contentBlocks {
                        guard (block["type"] as? String) == "toolCall",
                              let callId = block["id"] as? String,
                              let name = block["name"] as? String
                        else { continue }
                        pendingTools.append(PendingTool(
                            callId: callId,
                            name: name,
                            argsPreview: Self.argsPreview(block["arguments"]),
                            assistantEntryId: entryId ?? "",
                            modelEnd: finalEnd
                        ))
                    }
                }
            } else if role == "toolResult" {
                guard let callId = msg["toolCallId"] as? String else { continue }
                guard let end = Self.finiteInt64(msg["timestamp"]) ?? envelopeTs else { continue }
                let toolName = (msg["toolName"] as? String) ?? "tool"
                toolResults[callId] = (
                    end: end,
                    isError: Self.isToolExecutionError(msg),
                    entryId: entryId,
                    toolName: toolName
                )
                if toolName == "task",
                   let details = msg["details"] as? [String: Any],
                   let results = details["results"] as? [[String: Any]]
                {
                    for res in results {
                        guard let childId = res["id"] as? String else { continue }
                        taskResults.append(TaskResultFact(
                            childId: childId,
                            agent: res["agent"] as? String,
                            task: res["task"] as? String,
                            durationMs: Self.finiteInt64(res["durationMs"]),
                            resultEntryId: entryId ?? "",
                            toolSpanEnd: end
                        ))
                    }
                }
            } else if role == "user", (msg["synthetic"] as? Bool) != true {
                guard let time = Self.finiteInt64(msg["timestamp"]) ?? envelopeTs else { continue }
                let label = Self.contentHead(msg["content"], max: Self.labelMax) ?? "user"
                turns.append((time: time, label: label, entryId: entryId))
            }
        }

        for pending in pendingTools {
            let marker = toolStarts[pending.callId]
            let result = toolResults[pending.callId]
            let start = marker?.start ?? pending.modelEnd
            let end: Int64
            let unterminated: Bool
            if let result {
                end = result.end
                unterminated = false
            } else if let exit = sessionExit, exit.pendingIds.contains(pending.callId) {
                end = exit.recordedAt
                unterminated = true
            } else {
                end = lastChainTs > 0 ? lastChainTs : start
                unterminated = true
            }

            spans.append(OmpStatsTraceSpan(
                id: "\(trackId):\(pending.assistantEntryId):\(pending.callId)",
                kind: "tool",
                start: start,
                end: max(start, end),
                label: Self.headText(pending.name, max: Self.labelMax),
                detail: marker?.detail ?? pending.argsPreview,
                entryId: result?.entryId ?? (pending.assistantEntryId.isEmpty ? nil : pending.assistantEntryId),
                toolCallId: pending.callId,
                model: nil,
                tokens: nil,
                cost: nil,
                ttft: nil,
                isError: result?.isError == true ? true : nil,
                unterminated: unterminated ? true : nil,
                childTrackId: nil
            ))
        }

        turns.sort { $0.time < $1.time }
        for (i, turn) in turns.enumerated() {
            let nextTime = i + 1 < turns.count ? turns[i + 1].time : Int64.max
            var end = turn.time
            for span in spans where span.start >= turn.time && span.start < nextTime && span.end > end {
                end = span.end
            }
            spans.append(OmpStatsTraceSpan(
                id: "\(trackId):\(turn.entryId ?? "turn\(i)")",
                kind: "turn",
                start: turn.time,
                end: end,
                label: turn.label,
                detail: nil,
                entryId: turn.entryId,
                toolCallId: nil,
                model: nil,
                tokens: nil,
                cost: nil,
                ttft: nil,
                isError: nil,
                unterminated: nil,
                childTrackId: nil
            ))
        }

        spans.sort { ($0.start, $0.end) < ($1.start, $1.end) }
        markers.sort { $0.time < $1.time }

        let firstActivity = spans.map(\.start).min()
        let lastActivity = spans.map(\.end).max()

        return TrackScan(
            track: OmpStatsTraceTrack(
                id: trackId,
                parentId: parentTrackId,
                label: "",
                agent: initAgent,
                model: initModel ?? firstAssistantModel,
                file: filePath,
                spans: spans,
                markers: markers
            ),
            taskResults: taskResults,
            requests: requests,
            toolCalls: pendingTools.count,
            unpricedRequests: unpricedRequests,
            cwd: cwd,
            title: slotTitle ?? headerTitle,
            headerTs: headerTs,
            firstActivity: firstActivity,
            lastActivity: lastActivity
        )
    }

    private func linkChildTracks(scan: TrackScan, childrenById: [String: TrackScan]) -> OmpStatsTraceTrack {
        var spans = scan.track.spans
        let trackId = scan.track.id
        var linked = Set<String>()

        for res in scan.taskResults {
            let child = childrenById[res.childId]
            if child != nil { linked.insert(res.childId) }
            let start: Int64
            let end: Int64
            if let child, let fa = child.firstActivity, let la = child.lastActivity {
                start = fa
                end = la
            } else if let dur = res.durationMs {
                start = res.toolSpanEnd - dur
                end = res.toolSpanEnd
            } else {
                continue
            }

            spans.append(OmpStatsTraceSpan(
                id: "\(trackId):\(res.resultEntryId):\(res.childId)",
                kind: "subagent",
                start: start,
                end: max(start, end),
                label: Self.headText(res.agent ?? res.childId, max: Self.labelMax),
                detail: res.task.map { Self.headText($0, max: Self.detailMax) },
                entryId: res.resultEntryId.isEmpty ? nil : res.resultEntryId,
                toolCallId: nil,
                model: child?.track.model,
                tokens: nil,
                cost: nil,
                ttft: nil,
                isError: nil,
                unterminated: nil,
                childTrackId: child?.track.id
            ))
        }

        for (stem, child) in childrenById where !linked.contains(stem) {
            guard let fa = child.firstActivity, let la = child.lastActivity else { continue }
            spans.append(OmpStatsTraceSpan(
                id: "\(trackId):sub:\(stem)",
                kind: "subagent",
                start: fa,
                end: max(fa, la),
                label: Self.headText(child.track.agent ?? child.track.label, max: Self.labelMax),
                detail: nil,
                entryId: nil,
                toolCallId: nil,
                model: child.track.model,
                tokens: nil,
                cost: nil,
                ttft: nil,
                isError: nil,
                unterminated: nil,
                childTrackId: child.track.id
            ))
        }

        spans.sort { ($0.start, $0.end) < ($1.start, $1.end) }
        return OmpStatsTraceTrack(
            id: scan.track.id,
            parentId: scan.track.parentId,
            label: scan.track.label,
            agent: scan.track.agent,
            model: scan.track.model,
            file: scan.track.file,
            spans: spans,
            markers: scan.track.markers
        )
    }

    private func assembleSessionTrace(
        rootScan: TrackScan,
        tracks: [OmpStatsTraceTrack],
        scans: [TrackScan],
        rootMtimeMs: Int64,
        etag: String
    ) -> OmpStatsSessionTrace {
        var updatedTracks = tracks
        if !updatedTracks.isEmpty {
            let main = updatedTracks[0]
            updatedTracks[0] = OmpStatsTraceTrack(
                id: main.id,
                parentId: main.parentId,
                label: "Main",
                agent: main.agent,
                model: main.model,
                file: main.file,
                spans: main.spans,
                markers: main.markers
            )
        }

        var startedAt: Int64?
        var endedAt: Int64?
        var intervals: [(Int64, Int64)] = []
        var toolCalls = 0
        var requests = 0
        var totalTokens = 0
        var costTotal = 0.0
        var unpricedRequests = 0

        struct ToolAgg {
            var calls = 0
            var errors = 0
            var totalMs: Int64 = 0
            var maxMs: Int64 = 0
        }
        var toolMap: [String: ToolAgg] = [:]

        for scan in scans {
            requests += scan.requests
            toolCalls += scan.toolCalls
            unpricedRequests += scan.unpricedRequests
            for span in scan.track.spans {
                intervals.append((span.start, span.end))
                if startedAt == nil || span.start < startedAt! { startedAt = span.start }
                if endedAt == nil || span.end > endedAt! { endedAt = span.end }
                if span.kind == "model" {
                    if let t = span.tokens { totalTokens += t }
                    if let c = span.cost { costTotal += c }
                } else if span.kind == "tool" {
                    let dur = span.end - span.start
                    var agg = toolMap[span.label] ?? ToolAgg()
                    agg.calls += 1
                    if span.isError == true { agg.errors += 1 }
                    agg.totalMs += dur
                    if dur > agg.maxMs { agg.maxMs = dur }
                    toolMap[span.label] = agg
                }
            }
        }

        var modelMs: Int64 = 0
        var toolMs: Int64 = 0
        var turns = 0
        if let main = updatedTracks.first {
            for span in main.spans {
                if span.kind == "model" { modelMs += span.end - span.start }
                else if span.kind == "tool" { toolMs += span.end - span.start }
                else if span.kind == "turn" { turns += 1 }
            }
        }

        let start = startedAt ?? rootScan.headerTs ?? rootMtimeMs
        let end = endedAt ?? start
        let wallMs = max(0, end - start)
        let covered = Self.unionLength(intervals)

        let toolStats = toolMap
            .map { tool, agg in
                OmpStatsTraceToolStat(
                    tool: tool,
                    calls: agg.calls,
                    errors: agg.errors,
                    totalMs: agg.totalMs,
                    maxMs: agg.maxMs
                )
            }
            .sorted { $0.totalMs > $1.totalMs }

        return OmpStatsSessionTrace(
            file: rootScan.track.file,
            title: rootScan.title,
            cwd: rootScan.cwd,
            startedAt: start,
            endedAt: end,
            mtimeMs: rootMtimeMs,
            etag: etag,
            tracks: updatedTracks,
            summary: OmpStatsTraceSummary(
                wallMs: wallMs,
                modelMs: modelMs,
                toolMs: toolMs,
                idleMs: max(0, wallMs - covered),
                turns: turns,
                requests: requests,
                toolCalls: toolCalls,
                subagents: max(0, updatedTracks.count - 1),
                totalTokens: totalTokens,
                costTotal: costTotal,
                unpricedRequests: unpricedRequests,
                toolStats: toolStats
            )
        )
    }

    private func activeChain(_ views: [[String: Any]]) -> [[String: Any]] {
        var byId: [String: [String: Any]] = [:]
        var last: [String: Any]?
        var hasAnyId = false
        for entry in views {
            if let id = entry["id"] as? String, !id.isEmpty {
                hasAnyId = true
                byId[id] = entry
                last = entry
            }
        }
        guard hasAnyId, let lastEntry = last else {
            return views
        }
        var keep = Set<String>()
        var cursor: [String: Any]? = lastEntry
        while let current = cursor {
            guard let id = current["id"] as? String, !keep.contains(id) else { break }
            keep.insert(id)
            if let parentId = current["parentId"] as? String {
                cursor = byId[parentId]
            } else {
                cursor = nil
            }
        }
        return views.filter { entry in
            guard let id = entry["id"] as? String else { return false }
            return keep.contains(id)
        }
    }

    // MARK: - JSONL Parsing

    private func discoverSessionFiles(under rootURL: URL) -> [String] {
        var result: [String] = []
        let rootPrefix = resolvedSessionsRootPath.hasSuffix("/")
            ? resolvedSessionsRootPath
            : resolvedSessionsRootPath + "/"
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        for case let fileURL as URL in enumerator {
            guard fileURL.lastPathComponent.hasSuffix(".jsonl") else { continue }
            let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if vals?.isSymbolicLink == true {
                let resolved = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolved.hasPrefix(rootPrefix) else { continue }
                result.append(resolved)
            } else if vals?.isRegularFile == true {
                result.append(fileURL.resolvingSymlinksInPath().standardizedFileURL.path)
            }
        }
        return result
    }

    private func parseRawEntries(from data: Data) -> [[String: Any]] {
        guard let content = String(data: data, encoding: .utf8) else { return [] }
        var entries: [[String: Any]] = []
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, let lineData = line.data(using: .utf8) else { continue }
            if let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
                entries.append(obj)
            }
        }
        return entries
    }

    private func readEntryObject(filePath: String, entryId: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)) else { return nil }
        for obj in parseRawEntries(from: data) {
            if let id = obj["id"] as? String, id == entryId {
                return obj
            }
        }
        return nil
    }

    private func parseSessionFile(at filePath: String, mtimeMs: Int64, size: UInt64) -> ParsedSessionFile? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)) else { return nil }
        let entries = parseRawEntries(from: data)

        let rootPrefix = resolvedSessionsRootPath.hasSuffix("/")
            ? resolvedSessionsRootPath
            : resolvedSessionsRootPath + "/"
        let rel = filePath.hasPrefix(rootPrefix) ? String(filePath.dropFirst(rootPrefix.count)) : filePath
        let segments = rel.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

        let fileName = URL(fileURLWithPath: filePath).lastPathComponent
        let agentType: String
        if fileName == "__advisor.jsonl" || (fileName.hasPrefix("__advisor.") && fileName.hasSuffix(".jsonl")) {
            agentType = "advisor"
        } else if segments.count <= 2 {
            agentType = "main"
        } else {
            agentType = "subagent"
        }

        var title: String?
        var cwd: String?
        var headerTs: Int64?

        for entry in entries {
            let type = entry["type"] as? String
            if type == "title", let t = entry["title"] as? String {
                title = t
            } else if type == "session" {
                if let c = entry["cwd"] as? String, !c.isEmpty { cwd = c }
                if title == nil, let t = entry["title"] as? String { title = t }
                if let tsStr = entry["timestamp"] as? String { headerTs = Self.parseISOTimestampMs(tsStr) }
            }
        }

        let decodedFolder = Self.extractFolderFromRelativeSegments(segments)
        let folder = (cwd?.isEmpty == false ? cwd! : decodedFolder)

        var messages: [ParsedMessageRecord] = []
        var toolCalls: [ParsedToolCallRecord] = []
        var toolCallIndexById: [String: Int] = [:]
        var userMessages: [ParsedUserMessageRecord] = []
        var waitingUserByEntryId: [String: Int] = [:]
        var unlinkedUserIndices: [Int] = []
        var compactions: [ParsedCompactionRecord] = []
        var models = Set<String>()
        var convRequests = 0
        var totalTokensSum = 0
        var totalCostSum = 0.0
        var unpricedCount = 0

        for (lineIndex, entry) in entries.enumerated() {
            let type = entry["type"] as? String
            let entryId = (entry["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "line-\(lineIndex)"
            let parentId = entry["parentId"] as? String
            let envelopeTs = (entry["timestamp"] as? String).flatMap(Self.parseISOTimestampMs) ?? 0

            if type == "compaction" {
                let method = entry["method"] as? String
                if (method == nil || method == "snapcompact"),
                   let before = Self.finiteInt(entry["tokensBefore"]),
                   let after = Self.finiteInt(entry["tokensAfter"]),
                   envelopeTs > 0
                {
                    compactions.append(ParsedCompactionRecord(
                        sessionFile: filePath,
                        entryId: entryId,
                        folder: folder,
                        timestamp: envelopeTs,
                        tokensBefore: before,
                        tokensAfter: after
                    ))
                }
                continue
            }

            if type == "model_usage" {
                guard let model = entry["model"] as? String,
                      let provider = entry["provider"] as? String,
                      let usageObj = entry["usage"] as? [String: Any]
                else { continue }
                let api = (entry["api"] as? String) ?? ""
                let rawPurpose = (entry["purpose"] as? String)
                let purpose = (rawPurpose?.isEmpty == false) ? rawPurpose! : "unknown"
                let stopReason = (entry["stopReason"] as? String) ?? ((entry["errorMessage"] as? String) != nil ? "error" : "stop")
                let errorMessage = entry["errorMessage"] as? String
                let duration = Self.finiteDouble(entry["duration"]) ?? Self.finiteDouble(usageObj["durationMs"])
                let ttft = Self.finiteDouble(entry["ttft"]) ?? Self.finiteDouble(usageObj["ttftMs"])
                let record = Self.buildMessageRecord(
                    sessionFile: filePath,
                    entryId: entryId,
                    folder: folder,
                    model: model,
                    provider: provider,
                    api: api,
                    timestamp: envelopeTs,
                    duration: duration,
                    ttft: ttft,
                    stopReason: stopReason,
                    errorMessage: errorMessage,
                    usageObj: usageObj,
                    agentType: agentType,
                    purpose: purpose
                )
                messages.append(record)
                models.insert(model)
                totalTokensSum += record.usage.totalTokens
                totalCostSum += record.usage.cost.total
                if isUnpriced(record) { unpricedCount += 1 }
                if Self.sideChannelCategory(purpose: purpose) == nil {
                    convRequests += 1
                }
                continue
            }

            guard type == "message", let msg = entry["message"] as? [String: Any],
                  let role = msg["role"] as? String
            else {
                // Propagate ReplyTracker parent chain through non-message entries
                if type != "reset_boundary",
                   let pid = parentId,
                   let userIdx = waitingUserByEntryId[pid],
                   let eid = entry["id"] as? String
                {
                    waitingUserByEntryId[eid] = userIdx
                }
                continue
            }

            if role == "user" {
                let synthetic = (msg["synthetic"] as? Bool) == true
                let attribution = msg["attribution"] as? String
                if !synthetic && attribution != "agent" {
                    let text = Self.extractUserText(msg["content"])
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        let ts = Self.finiteInt64(msg["timestamp"]) ?? envelopeTs
                        let metrics = Self.computeFrustrationMetrics(trimmed)
                        let idx = userMessages.count
                        userMessages.append(ParsedUserMessageRecord(
                            sessionFile: filePath,
                            entryId: entryId,
                            folder: folder,
                            timestamp: ts,
                            model: nil,
                            provider: nil,
                            proseNonEmpty: !metrics.prose.isEmpty,
                            yelling: metrics.yelling,
                            profanity: metrics.profanity,
                            anguish: metrics.anguish,
                            negation: metrics.negation,
                            repetition: metrics.repetition,
                            blame: metrics.blame
                        ))
                        if let eid = entry["id"] as? String, !eid.isEmpty {
                            waitingUserByEntryId[eid] = idx
                        }
                        unlinkedUserIndices.append(idx)
                    }
                }
                continue
            }

            if role == "assistant" {
                guard let model = msg["model"] as? String,
                      let provider = msg["provider"] as? String,
                      let usageObj = msg["usage"] as? [String: Any]
                else { continue }

                let api = (msg["api"] as? String) ?? ""
                let msgTs = Self.finiteInt64(msg["timestamp"])
                let timestamp = (msgTs != nil && msgTs! > 0) ? msgTs! : envelopeTs
                let duration = Self.finiteDouble(msg["duration"]) ?? Self.finiteDouble(usageObj["durationMs"])
                let ttft = Self.finiteDouble(msg["ttft"]) ?? Self.finiteDouble(usageObj["ttftMs"])
                let errorMessage = msg["errorMessage"] as? String
                let stopReason = (msg["stopReason"] as? String) ?? (errorMessage != nil ? "error" : "aborted")

                let record = Self.buildMessageRecord(
                    sessionFile: filePath,
                    entryId: entryId,
                    folder: folder,
                    model: model,
                    provider: provider,
                    api: api,
                    timestamp: timestamp,
                    duration: duration,
                    ttft: ttft,
                    stopReason: stopReason,
                    errorMessage: errorMessage,
                    usageObj: usageObj,
                    agentType: agentType,
                    purpose: nil
                )
                messages.append(record)
                models.insert(model)
                convRequests += 1
                totalTokensSum += record.usage.totalTokens
                totalCostSum += record.usage.cost.total
                if isUnpriced(record) { unpricedCount += 1 }

                // Link waiting user message to this assistant reply
                if let pid = parentId, let userIdx = waitingUserByEntryId[pid] {
                    userMessages[userIdx].model = model
                    userMessages[userIdx].provider = provider
                    waitingUserByEntryId = waitingUserByEntryId.filter { $0.value != userIdx }
                    unlinkedUserIndices.removeAll { $0 == userIdx }
                } else if !unlinkedUserIndices.isEmpty {
                    let userIdx = unlinkedUserIndices.removeLast()
                    if userMessages[userIdx].model == nil {
                        userMessages[userIdx].model = model
                        userMessages[userIdx].provider = provider
                    }
                    unlinkedUserIndices.removeAll()
                }

                // Extract toolCall blocks
                if let contentBlocks = msg["content"] as? [[String: Any]] {
                    let rawToolBlocks = contentBlocks.filter {
                        ($0["type"] as? String) == "toolCall" &&
                        ($0["id"] as? String) != nil &&
                        ($0["name"] as? String) != nil
                    }
                    let callsInTurn = rawToolBlocks.count
                    for block in rawToolBlocks {
                        guard let callId = block["id"] as? String,
                              let rawName = block["name"] as? String,
                              let toolName = Self.sanitizeToolName(rawName)
                        else { continue }
                        let argsChars: Int
                        if let args = block["arguments"],
                           JSONSerialization.isValidJSONObject(args),
                           let argsData = try? JSONSerialization.data(withJSONObject: args)
                        {
                            argsChars = argsData.count
                        } else {
                            argsChars = 2 // "{}"
                        }
                        let idx = toolCalls.count
                        toolCalls.append(ParsedToolCallRecord(
                            sessionFile: filePath,
                            entryId: entryId,
                            toolCallId: callId,
                            folder: folder,
                            toolName: toolName,
                            model: model,
                            provider: provider,
                            timestamp: timestamp,
                            agentType: agentType,
                            callsInTurn: callsInTurn,
                            argsChars: argsChars,
                            resultChars: 0,
                            isError: false
                        ))
                        toolCallIndexById[callId] = idx
                    }
                }
                continue
            }

            if role == "toolResult" {
                guard let callId = msg["toolCallId"] as? String, !callId.isEmpty else { continue }
                let resultChars = Self.extractToolResultChars(msg["content"])
                let isErr = Self.isToolExecutionError(msg)
                if let idx = toolCallIndexById[callId] {
                    toolCalls[idx].resultChars = resultChars
                    toolCalls[idx].isError = isErr
                }
                continue
            }
        }

        let msgStarts = messages.map(\.timestamp).filter { $0 > 0 }
        let msgEnds = messages.map { $0.timestamp + Int64(($0.duration ?? 0).rounded()) }.filter { $0 > 0 }
        let startedAt = msgStarts.min() ?? headerTs ?? mtimeMs
        let endedAt = max(msgEnds.max() ?? startedAt, startedAt)

        return ParsedSessionFile(
            filePath: filePath,
            mtimeMs: mtimeMs,
            size: size,
            agentType: agentType,
            folder: folder,
            title: title,
            cwd: cwd,
            startedAt: startedAt,
            endedAt: endedAt,
            messages: messages,
            toolCalls: toolCalls,
            userMessages: userMessages,
            compactions: compactions,
            models: models,
            conversationRequestCount: convRequests,
            totalTokensSum: totalTokensSum,
            totalCostSum: totalCostSum,
            unpricedCount: unpricedCount
        )
    }

    // MARK: - Static Helpers

    private static func buildMessageRecord(
        sessionFile: String,
        entryId: String,
        folder: String,
        model: String,
        provider: String,
        api: String,
        timestamp: Int64,
        duration: Double?,
        ttft: Double?,
        stopReason: String,
        errorMessage: String?,
        usageObj: [String: Any],
        agentType: String,
        purpose: String?
    ) -> ParsedMessageRecord {
        let input = finiteInt(usageObj["input"]) ?? 0
        let output = finiteInt(usageObj["output"]) ?? 0
        let cacheRead = finiteInt(usageObj["cacheRead"]) ?? 0
        let cacheWrite = finiteInt(usageObj["cacheWrite"]) ?? 0
        let totalTokens = resolveUsageTotal(usageObj)
        let premiumRequests = finiteDouble(usageObj["premiumRequests"]) ?? 0
        let aiuObj = usageObj["aiu"] as? [String: Any]
        let aiuNano = finiteDouble(aiuObj?["nano"])
        let aiu = aiuNano.map { OmpStatsAiuUsage(nano: $0) }

        let costObj = usageObj["cost"] as? [String: Any]
        let costMissing = (costObj == nil)
        let costInput = finiteDouble(costObj?["input"]) ?? 0
        let costOutput = finiteDouble(costObj?["output"]) ?? 0
        let costCacheRead = finiteDouble(costObj?["cacheRead"]) ?? 0
        let costCacheWrite = finiteDouble(costObj?["cacheWrite"]) ?? 0
        let costTotal = finiteDouble(costObj?["total"]) ?? (costInput + costOutput + costCacheRead + costCacheWrite)

        let noCacheInputCost: Double
        let cachedPromptCost: Double
        if input > 0 && costInput > 0 {
            let inputRate = costInput / Double(input)
            noCacheInputCost = inputRate * Double(input + cacheRead + cacheWrite)
            cachedPromptCost = costInput + costCacheRead + costCacheWrite
        } else {
            noCacheInputCost = 0
            cachedPromptCost = 0
        }

        let costUnpriced = (costMissing && totalTokens > 0 && timestamp == 0) || provider == "xai-oauth"

        return ParsedMessageRecord(
            assignedId: 0,
            sessionFile: sessionFile,
            entryId: entryId,
            folder: folder,
            model: model,
            provider: provider,
            api: api,
            timestamp: timestamp,
            duration: duration,
            ttft: ttft,
            stopReason: stopReason,
            errorMessage: errorMessage,
            usage: OmpStatsUsage(
                input: input,
                output: output,
                cacheRead: cacheRead,
                cacheWrite: cacheWrite,
                totalTokens: totalTokens,
                premiumRequests: premiumRequests,
                aiu: aiu,
                cost: OmpStatsUsageCost(
                    input: costInput,
                    output: costOutput,
                    cacheRead: costCacheRead,
                    cacheWrite: costCacheWrite,
                    total: costTotal
                )
            ),
            costUnpriced: costUnpriced,
            noCacheInputCost: noCacheInputCost,
            cachedPromptCost: cachedPromptCost,
            agentType: agentType,
            purpose: purpose
        )
    }

    private func toPublicMessageStats(_ msg: ParsedMessageRecord) -> OmpStatsMessageStats {
        OmpStatsMessageStats(
            id: msg.assignedId,
            sessionFile: msg.sessionFile,
            entryId: msg.entryId,
            folder: msg.folder,
            model: msg.model,
            provider: msg.provider,
            api: msg.api,
            timestamp: msg.timestamp,
            duration: msg.duration,
            ttft: msg.ttft,
            stopReason: msg.stopReason,
            errorMessage: msg.errorMessage,
            usage: msg.usage,
            costUnpriced: isUnpriced(msg)
        )
    }

    private static func canonicalizeDirectoryURL(_ url: URL) -> URL {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        if FileManager.default.fileExists(atPath: resolved.path) {
            return resolved
        }
        // Resolve the deepest existing ancestor so `/var/...` -> `/private/var/...` matches even before mkdir.
        var tail: [String] = []
        var cursor = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: cursor.path) && cursor.path != "/" {
            tail.append(cursor.lastPathComponent)
            cursor = cursor.deletingLastPathComponent()
        }
        var base = cursor.resolvingSymlinksInPath().standardizedFileURL
        for component in tail.reversed() {
            base.appendPathComponent(component)
        }
        return base.standardizedFileURL
    }

    private static func extractFolderFromRelativeSegments(_ segments: [String]) -> String {
        guard let projectDir = segments.first, !projectDir.isEmpty else { return "/" }
        if projectDir.hasPrefix("--") {
            var trimmed = String(projectDir.dropFirst(2))
            if trimmed.hasSuffix("--") {
                trimmed = String(trimmed.dropLast(2))
            }
            return "/" + trimmed.replacingOccurrences(of: "--", with: "/")
        }
        return projectDir.replacingOccurrences(of: "--", with: "/")
    }

    private static func matchesProject(_ candidate: String, project: String) -> Bool {
        let normCand = candidate.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let normProj = project.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if normProj.isEmpty { return true }
        return normCand == normProj || normCand.hasPrefix(normProj + "/")
    }

    private static func parseISOTimestampMs(_ value: String) -> Int64? {
        if let d = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value) {
            return Int64((d.timeIntervalSince1970 * 1000.0).rounded())
        }
        if let d = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(value) {
            return Int64((d.timeIntervalSince1970 * 1000.0).rounded())
        }
        return nil
    }

    private static func finiteDouble(_ value: Any?) -> Double? {
        if let n = value as? NSNumber {
            // Avoid treating JSON booleans as numbers.
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        return nil
    }

    private static func finiteInt(_ value: Any?) -> Int? {
        guard let d = finiteDouble(value) else { return nil }
        return Int(d)
    }

    private static func finiteInt64(_ value: Any?) -> Int64? {
        guard let d = finiteDouble(value) else { return nil }
        return Int64(d)
    }

    private static func resolveUsageTotal(_ usage: [String: Any]?) -> Int {
        guard let usage else { return 0 }
        if let total = finiteInt(usage["totalTokens"]) {
            return total
        }
        let orch = usage["orchestration"] as? [String: Any]
        return (finiteInt(usage["input"]) ?? 0)
            + (finiteInt(usage["output"]) ?? 0)
            + (finiteInt(usage["cacheRead"]) ?? 0)
            + (finiteInt(usage["cacheWrite"]) ?? 0)
            + (finiteInt(orch?["input"]) ?? 0)
            + (finiteInt(orch?["output"]) ?? 0)
            + (finiteInt(orch?["cacheRead"]) ?? 0)
    }

    private static func sanitizeToolName(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_.:-"))
        if trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) {
            return trimmed
        }
        var prefix = ""
        for scalar in trimmed.unicodeScalars {
            if allowed.contains(scalar) {
                prefix.unicodeScalars.append(scalar)
            } else {
                break
            }
        }
        return prefix.isEmpty ? nil : prefix
    }

    private static func isToolExecutionError(_ msg: [String: Any]) -> Bool {
        guard (msg["isError"] as? Bool) == true else { return false }
        if let details = msg["details"] as? [String: Any],
           (details["__synthetic"] as? Bool) == true,
           (details["executed"] as? Bool) == false
        {
            return false
        }
        return true
    }

    private static func extractToolResultChars(_ content: Any?) -> Int {
        if let str = content as? String { return str.count }
        guard let blocks = content as? [[String: Any]] else { return 0 }
        var total = 0
        for block in blocks {
            if (block["type"] as? String) == "text", let text = block["text"] as? String {
                total += text.count
            }
        }
        return total
    }

    private static func extractUserText(_ content: Any?) -> String {
        if let str = content as? String { return str }
        guard let blocks = content as? [[String: Any]] else { return "" }
        var parts: [String] = []
        for block in blocks {
            if (block["type"] as? String) == "text", let text = block["text"] as? String {
                parts.append(text)
            }
        }
        return parts.joined()
    }

    private static let sideChannelCategoryByPurpose: [String: String] = [
        "title": "title", "title-fork": "title", "title-drift": "title",
        "job-widget": "progress", "job-caption": "progress", "task-completion-probe": "progress",
        "judge": "judge", "judge_batch": "judge",
        "find": "find",
        "auto-thinking": "thinking",
        "auto-graph": "visualization",
        "auto-prewalk": "workflow", "auto-parallel": "workflow", "unexpected-stop": "workflow",
        "memory": "memory", "memory-relevance": "memory",
        "ttsr": "rules",
        "composer-prediction": "composer",
        "cache-warm": "cache",
    ]

    private static func sideChannelCategory(purpose: String?) -> String? {
        guard let purpose else { return nil }
        let base: String
        if let colonIdx = purpose.firstIndex(of: ":"), colonIdx > purpose.startIndex {
            base = String(purpose[..<colonIdx])
        } else {
            base = purpose
        }
        if base == "discarded-turn" { return nil }
        return sideChannelCategoryByPurpose[base] ?? base
    }

    private static let judgmentApis: Set<String> = [
        "typesafe",
        "openrouter-decisions",
        "workers-ai-systemone",
        "openai-decisions",
        "google-decisions",
        "liquid-systemone",
        "nace-systemone",
        "ollama-systemone",
        "subq-systemone",
        "stencil-systemone",
    ]

    private static func isJudgmentApi(_ api: String) -> Bool {
        judgmentApis.contains(api)
    }

    // MARK: - Trace Text Helpers

    private static func headText(_ value: String, max: Int) -> String {
        let collapsed = value.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if collapsed.count > max {
            return String(collapsed.prefix(max - 1)) + "…"
        }
        return collapsed
    }

    private static func contentHead(_ content: Any?, max: Int) -> String? {
        if let str = content as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : headText(str, max: max)
        }
        guard let blocks = content as? [[String: Any]] else { return nil }
        for block in blocks {
            if (block["type"] as? String) == "text",
               let text = block["text"] as? String,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return headText(text, max: max)
            }
        }
        return nil
    }

    private static func toolStartDetail(_ data: [String: Any]) -> String? {
        var candidate: String?
        if let args = data["args"] as? [String: Any] {
            if let cmd = args["command"] as? String { candidate = cmd }
            else if let path = args["path"] as? String { candidate = path }
        }
        if candidate == nil, let intent = data["intent"] as? String {
            candidate = intent
        }
        guard let str = candidate, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return headText(str, max: detailMax)
    }

    private static func argsPreview(_ args: Any?) -> String? {
        guard let args, JSONSerialization.isValidJSONObject(args),
              let data = try? JSONSerialization.data(withJSONObject: args),
              let str = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return headText(str, max: detailMax)
    }

    private static func compactTokens(_ value: Any?) -> String {
        guard let n = finiteInt(value) else { return "?" }
        return n >= 1000 ? "\(Int((Double(n) / 1000.0).rounded()))k" : String(n)
    }

    private static func unionLength(_ rawIntervals: [(Int64, Int64)]) -> Int64 {
        guard !rawIntervals.isEmpty else { return 0 }
        let sorted = rawIntervals.sorted { ($0.0, $0.1) < ($1.0, $1.1) }
        var total: Int64 = 0
        var curStart = sorted[0].0
        var curEnd = sorted[0].1
        for (s, e) in sorted.dropFirst() {
            if s > curEnd {
                total += curEnd - curStart
                curStart = s
                curEnd = e
            } else if e > curEnd {
                curEnd = e
            }
        }
        return total + (curEnd - curStart)
    }

    // MARK: - Frustration Heuristics (mirrors upstream user-metrics.ts)

    private struct FrustrationMetrics {
        let prose: String
        let yelling: Int
        let profanity: Int
        let anguish: Int
        let negation: Int
        let repetition: Int
        let blame: Int
    }

    private static let profanityWords: Set<String> = [
        "fuck", "fucks", "fucked", "fucking", "fuckin", "fucker", "fuckers", "fuckup", "fuckups",
        "fuckhead", "fuckheads", "fuckface", "fuckwit", "fuckwits", "fucktard", "fuckery", "fuckoff",
        "motherfucker", "motherfuckers", "motherfucking", "clusterfuck", "ratfuck", "unfuck",
        "fk", "fks", "fking", "fkin", "fker", "fck", "fcks", "fcking", "fckin", "fcker", "fuk",
        "fuking", "fukin", "eff", "effs", "effed", "effing", "frick", "fricks", "fricked", "fricking",
        "frickin", "freaking", "freakin", "freaked",
        "shit", "shits", "shat", "shitty", "shittier", "shittiest", "shite", "shites", "shited",
        "shitting", "shitter", "shitters", "shithead", "shitheads", "shitshow", "shitstorm",
        "shitstain", "shitfaced", "shitload", "shitbag", "shitcan", "shitcanned", "shitpost",
        "shitposting", "bullshit", "bullshits", "bullshitting", "bullshitter", "horseshit",
        "batshit", "dogshit", "dipshit", "jackshit", "dumbshit", "holyshit",
        "damn", "damns", "damned", "damning", "dammit", "goddamn", "goddamned", "goddamnit",
        "goddammit", "darn", "darns", "darned", "darnit", "dang", "danged", "dangit", "hell",
        "hells", "heck", "hecks", "heckin", "gosh", "bloody", "bollocks", "bollox",
        "crap", "craps", "crappy", "crappier", "crappiest", "crapped", "crapping", "crapload", "crapola",
        "piss", "pisses", "pissed", "pissing", "pisser", "pisspoor", "pisstake", "pisshead",
        "ass", "asses", "asshole", "assholes", "asshat", "asshats", "asswipe", "asswipes",
        "assclown", "assbag", "asskisser", "dumbass", "dumbasses", "jackass", "jackasses",
        "smartass", "smartasses", "badass", "badasses", "lazyass", "fatass", "hardass", "halfass",
        "halfassed", "arse", "arsed", "arsehole", "arseholes", "arsewipe",
        "bitch", "bitches", "bitched", "bitching", "bitchy", "bitchier", "bitchiest", "sonofabitch",
        "biatch", "biotch", "cunt", "cunts", "cunty", "cuntish", "twat", "twats", "twatty",
        "bastard", "bastards", "dick", "dicks", "dickhead", "dickheads", "dickish", "dickwad",
        "dickwads", "dickface", "dickbag", "prick", "pricks", "prickish", "cock", "cocks",
        "cocky", "cockier", "cockiest", "cockhead", "cockblock", "cocksucker", "cocksuckers",
        "knobhead", "knobheads", "knobend", "wanker", "wankers", "wankery", "tosser", "tossers",
        "jerkoff", "jerkoffs", "douche", "douches", "douchebag", "douchebags", "douchey",
        "scumbag", "scumbags", "scum", "sleazebag", "sleazeball", "slimeball", "lowlife",
        "lowlifes", "deadbeat", "idiot", "idiots", "idiotic", "idiocy", "stupid", "stupider",
        "stupidest", "stupidity", "moron", "morons", "moronic", "imbecile", "imbeciles",
        "retard", "retards", "retarded", "dumb", "dumber", "dumbest", "dumbo", "fool", "fools",
        "foolish", "foolery", "clown", "clowns", "clownish", "buffoon", "buffoons", "simpleton",
        "halfwit", "halfwits", "nitwit", "nitwits", "dimwit", "dimwits", "dolt", "dolts", "doltish",
        "knucklehead", "knuckleheads", "blockhead", "blockheads", "lamebrain", "airhead", "airheads",
        "scatterbrain", "numbnuts", "numbskull", "numpty", "numpties", "muppet", "muppets",
        "pillock", "pillocks", "plonker", "plonkers", "prat", "prats", "berk", "berks", "ninny",
        "ninnies", "dingbat", "dingbats", "putz", "putzes", "schmuck", "schmucks", "jerk", "jerks",
        "jerkface", "gits", "sod", "sodding", "bugger", "buggered", "suck", "sucks", "sucked",
        "sucking", "sucky", "suckage", "trashy", "jesus", "christ", "jeez", "jeezus", "sheesh",
        "godsake", "wtf", "wth", "wtaf", "stfu", "gtfo", "omfg", "omg", "ffs", "jfc", "kys",
        "fml", "smh", "smdh", "smfh", "idgaf", "idfc", "lmfao", "fubar", "snafu",
    ]

    private static func stripStructuredContent(_ text: String) -> String {
        var s = text
        s = s.replacingOccurrences(of: "```[\\s\\S]*?```", with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: "<([A-Za-z][\\w-]*)\\b[^>]*>[\\s\\S]*?</\\1>", with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: "</?[A-Za-z][\\w-]*\\b[^>]*\\/?>", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "`[^`\\n]*`", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\bhttps?://\\S+", with: " ", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "(^|\\s)@[\\w./-]+", with: "$1 ", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?m)^[ \\t]*>.*$", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\[Image #\\d+\\]", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\x1B\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
        return s
    }

    private static func countRegexMatches(_ text: String, pattern: String, options: NSRegularExpression.Options = []) -> Int {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return 0 }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.numberOfMatches(in: text, options: [], range: range)
    }

    private static func countYellingSentences(_ text: String) -> Int {
        var count = 0
        let sentences = text.components(separatedBy: CharacterSet(charactersIn: ".!?\n"))
        for sentence in sentences {
            var totalLetters = 0
            var upperLetters = 0
            for scalar in sentence.unicodeScalars where CharacterSet.letters.contains(scalar) {
                totalLetters += 1
                if CharacterSet.uppercaseLetters.contains(scalar) {
                    upperLetters += 1
                }
            }
            guard totalLetters >= 4, Double(upperLetters) / Double(totalLetters) > 0.5 else { continue }
            let upperRuns = countRegexMatches(sentence, pattern: "\\p{Lu}{2,}")
            if upperRuns >= 2 || countRegexMatches(sentence, pattern: "(\\p{Lu})\\1\\1") > 0 {
                count += 1
            }
        }
        return count
    }

    private static func countProfanity(_ text: String) -> Int {
        guard let regex = try? NSRegularExpression(pattern: "\\b[A-Za-z]+\\b") else { return 0 }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: range)
        var count = 0
        for m in matches {
            if let swiftRange = Range(m.range, in: text) {
                let word = text[swiftRange].lowercased()
                if profanityWords.contains(word) { count += 1 }
            }
        }
        return count
    }

    private static func computeFrustrationMetrics(_ text: String) -> FrustrationMetrics {
        let prose = stripStructuredContent(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prose.isEmpty else {
            return FrustrationMetrics(prose: "", yelling: 0, profanity: 0, anguish: 0, negation: 0, repetition: 0, blame: 0)
        }
        let nonEmptyLines = prose.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .count
        if nonEmptyLines >= 3 {
            return FrustrationMetrics(prose: prose, yelling: 0, profanity: 0, anguish: 0, negation: 0, repetition: 0, blame: 0)
        }

        let anguishPatterns = [
            "no{3,}", "a+h{2,}", "u+r?g+h+", "a+r+g+h+", "g+r{2,}",
            "st+o{3,}p+", "w+h+y{3,}", "f+u{3,}c*k*", "wtf{3,}", "o+m+g{2,}",
            "ye+s{3,}", "g+o+d{3,}", "br+u+h{2,}"
        ].joined(separator: "|")

        let anguish = countRegexMatches(prose, pattern: "[!?][!?1]{2,}")
            + countRegexMatches(prose, pattern: "\\b(?:\(anguishPatterns))\\b", options: [.caseInsensitive])
            + countRegexMatches(prose, pattern: "\\bdude\\b", options: [.caseInsensitive])
            + countRegexMatches(prose, pattern: "(?<=^|[\\s.!?])[:;]-?\\(+")

        let negation = countRegexMatches(
            prose,
            pattern: "^[ \\t]*(?:(?:nope|nah|nvm|wrong|incorrect)\\b|no(?=\\s*(?:[,.!?;:\\u2013\\u2014]|-(?!\\w)|$|(?:i|im|u|you|ur|we|it|its|that|thats|this|the|they|theyre|he|she|man|dude|bro|wait|dont|not|stop|just|again|please|plz|but|actually|literally|seriously|sorry|no|never|nothing|wtf|why|what|wrong)\\b)))",
            options: [.caseInsensitive]
        ) + countRegexMatches(
            prose,
            pattern: "\\b(?:that['\\u2019]?s\\s+not\\s+(?:what|right|it)|not\\s+what\\s+i\\s+(?:meant|asked|said|wanted)|makes\\s+(?:no|zero)\\s+sense)\\b",
            options: [.caseInsensitive]
        )

        let repetition = countRegexMatches(
            prose,
            pattern: "\\b(?:(?:like|as)\\s+i\\s+(?:said|told\\s+you|asked)|i\\s+(?:meant|said|told\\s+you|asked\\s+you|already\\s+(?:said|told|did|asked|wrote)))\\b",
            options: [.caseInsensitive]
        ) + countRegexMatches(
            prose,
            pattern: "\\bstill\\s+(?:doesn['\\u2019]?t|doesnt|isn['\\u2019]?t|isnt|not|broken|wrong|fails|failing|the\\s+same|same)\\b",
            options: [.caseInsensitive]
        )

        let blame = countRegexMatches(
            prose,
            pattern: "\\byou\\s+(?:didn['\\u2019]?t|did\\s+not|broke|missed|forgot|keep|always|never|still|ignored)\\b",
            options: [.caseInsensitive]
        ) + countRegexMatches(
            prose,
            pattern: "\\bwhy\\s+(?:would|did)\\s+(?:you|u)\\b",
            options: [.caseInsensitive]
        ) + countRegexMatches(
            prose,
            pattern: "(?:^|(?<=[.!?\\n]))\\s*stop\\s+\\w+ing\\b",
            options: [.caseInsensitive, .anchorsMatchLines]
        )

        return FrustrationMetrics(
            prose: prose,
            yelling: countYellingSentences(prose),
            profanity: countProfanity(prose),
            anguish: anguish,
            negation: negation,
            repetition: repetition,
            blame: blame
        )
    }
}
