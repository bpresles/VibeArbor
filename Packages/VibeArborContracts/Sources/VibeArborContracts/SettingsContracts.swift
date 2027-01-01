import Foundation

/// App-wide appearance preference.
public enum AppAppearanceMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system:
            return "System"
        case .light:
            return "Light"
        case .dark:
            return "Dark"
        }
    }
}

/// Bundled or system monospace font choices for the terminal emulator.
public enum TerminalFontChoice: String, Codable, Sendable, CaseIterable, Identifiable {
    case hackNerdFont
    case sfMono
    case menlo

    public var id: String { rawValue }

    public var postScriptName: String {
        switch self {
        case .hackNerdFont:
            return "HackNFM-Regular"
        case .sfMono:
            return "SFMono-Regular"
        case .menlo:
            return "Menlo-Regular"
        }
    }

    public var displayName: String {
        switch self {
        case .hackNerdFont:
            return "Hack Nerd Font Mono"
        case .sfMono:
            return "SF Mono (System)"
        case .menlo:
            return "Menlo"
        }
    }
}

/// Bundled or system monospace font choices for the code editor.
public enum EditorFontChoice: String, Codable, Sendable, CaseIterable, Identifiable {
    case sfMono
    case hackNerdFont
    case menlo

    public var id: String { rawValue }

    public var postScriptName: String {
        switch self {
        case .sfMono:
            return "SFMono-Regular"
        case .hackNerdFont:
            return "HackNFM-Regular"
        case .menlo:
            return "Menlo-Regular"
        }
    }

    public var displayName: String {
        switch self {
        case .sfMono:
            return "SF Mono (System)"
        case .hackNerdFont:
            return "Hack Nerd Font Mono"
        case .menlo:
            return "Menlo"
        }
    }
}

/// Preferred formatter engine for the code editor.
public enum EditorFormatterPreference: String, Codable, Sendable, CaseIterable, Identifiable {
    case auto
    case biome
    case prettier
    case eslint

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto:
            return "Auto"
        case .biome:
            return "Biome"
        case .prettier:
            return "Prettier"
        case .eslint:
            return "ESLint"
        }
    }
}

/// Immutable snapshot of user-configurable VibeArbor preferences with clamped safe defaults.
public struct AppSettingsSnapshot: Codable, Sendable, Equatable {
    public static let fontSizeRange: ClosedRange<Double> = 10.0...24.0
    public static let sessionCostRange: ClosedRange<Double> = 0.0...1000.0
    public static let copilotDebounceRange: ClosedRange<Int> = 150...1500

    public var appearanceMode: AppAppearanceMode
    public var keepAwakeDuringAgentRuns: Bool
    public var terminalFont: TerminalFontChoice
    public var terminalFontSize: Double
    public var editorFont: EditorFontChoice
    public var editorFontSize: Double
    public var defaultDevServerAllowLAN: Bool
    public var ompStatuslineEnabled: Bool
    public var ompShowThinkingBlocks: Bool
    public var ompSessionWarnCostUSD: Double
    public var ompSessionMaxCostUSD: Double
    public var gitUserName: String
    public var gitUserEmail: String
    public var editorFormatter: EditorFormatterPreference
    public var editorFormatOnSave: Bool
    public var terminalOptionAsMetaKey: Bool
    public var editorCopilotEnabled: Bool
    public var editorCopilotModel: String
    public var editorCopilotDebounceMs: Int
    public var editorCopilotBlockSensitiveFiles: Bool
    public var editorInlineAIProviderID: String
    public var cloudAIDataConsentGranted: Bool
    public var consentedCloudAIHosts: [String]

    public init(
        appearanceMode: AppAppearanceMode = .system,
        keepAwakeDuringAgentRuns: Bool = true,
        terminalFont: TerminalFontChoice = .hackNerdFont,
        terminalFontSize: Double = 13.5,
        editorFont: EditorFontChoice = .sfMono,
        editorFontSize: Double = 13.5,
        defaultDevServerAllowLAN: Bool = false,
        ompStatuslineEnabled: Bool = true,
        ompShowThinkingBlocks: Bool = true,
        ompSessionWarnCostUSD: Double = 5.0,
        ompSessionMaxCostUSD: Double = 25.0,
        gitUserName: String = "",
        gitUserEmail: String = "",
        editorFormatter: EditorFormatterPreference = .auto,
        editorFormatOnSave: Bool = false,
        terminalOptionAsMetaKey: Bool = false,
        editorCopilotEnabled: Bool = false,
        editorCopilotModel: String = "",
        editorCopilotDebounceMs: Int = 350,
        editorCopilotBlockSensitiveFiles: Bool = true,
        editorInlineAIProviderID: String = "",
        cloudAIDataConsentGranted: Bool = false,
        consentedCloudAIHosts: [String] = []
    ) {
        self.appearanceMode = appearanceMode
        self.keepAwakeDuringAgentRuns = keepAwakeDuringAgentRuns
        self.terminalFont = terminalFont
        self.terminalFontSize = Self.clampFontSize(terminalFontSize, fallback: 13.5)
        self.editorFont = editorFont
        self.editorFontSize = Self.clampFontSize(editorFontSize, fallback: 13.5)
        self.defaultDevServerAllowLAN = defaultDevServerAllowLAN
        self.ompStatuslineEnabled = ompStatuslineEnabled
        self.ompShowThinkingBlocks = ompShowThinkingBlocks
        let clampedMaxCost = Self.clampSessionCostUSD(ompSessionMaxCostUSD, fallback: 25.0)
        let rawClampedWarn = Self.clampSessionCostUSD(ompSessionWarnCostUSD, fallback: 5.0)
        let clampedWarnCost = clampedMaxCost > 0 ? min(rawClampedWarn, clampedMaxCost) : rawClampedWarn
        self.ompSessionWarnCostUSD = clampedWarnCost
        self.ompSessionMaxCostUSD = clampedMaxCost
        self.gitUserName = Self.sanitizeGitIdentityValue(gitUserName)
        self.gitUserEmail = Self.sanitizeGitIdentityValue(gitUserEmail)
        self.editorFormatter = editorFormatter
        self.editorFormatOnSave = editorFormatOnSave
        self.terminalOptionAsMetaKey = terminalOptionAsMetaKey
        self.editorCopilotEnabled = editorCopilotEnabled
        self.editorCopilotModel = Self.sanitizeCopilotModel(editorCopilotModel)
        self.editorCopilotDebounceMs = Self.clampCopilotDebounceMs(editorCopilotDebounceMs)
        self.editorCopilotBlockSensitiveFiles = editorCopilotBlockSensitiveFiles
        self.editorInlineAIProviderID = Self.sanitizeGitIdentityValue(editorInlineAIProviderID)
        self.cloudAIDataConsentGranted = cloudAIDataConsentGranted
        self.consentedCloudAIHosts = Self.sanitizeConsentedCloudAIHosts(consentedCloudAIHosts)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let appearanceMode = try container.decodeIfPresent(AppAppearanceMode.self, forKey: .appearanceMode) ?? .system
        let keepAwake = try container.decodeIfPresent(Bool.self, forKey: .keepAwakeDuringAgentRuns) ?? true
        let terminalFont = try container.decodeIfPresent(TerminalFontChoice.self, forKey: .terminalFont) ?? .hackNerdFont
        let terminalFontSize = try container.decodeIfPresent(Double.self, forKey: .terminalFontSize) ?? 13.5
        let editorFont = try container.decodeIfPresent(EditorFontChoice.self, forKey: .editorFont) ?? .sfMono
        let editorFontSize = try container.decodeIfPresent(Double.self, forKey: .editorFontSize) ?? 13.5
        let allowLAN = try container.decodeIfPresent(Bool.self, forKey: .defaultDevServerAllowLAN) ?? false
        let statusline = try container.decodeIfPresent(Bool.self, forKey: .ompStatuslineEnabled) ?? true
        let thinking = try container.decodeIfPresent(Bool.self, forKey: .ompShowThinkingBlocks) ?? true
        let warnCost = try container.decodeIfPresent(Double.self, forKey: .ompSessionWarnCostUSD) ?? 5.0
        let maxCost = try container.decodeIfPresent(Double.self, forKey: .ompSessionMaxCostUSD) ?? 25.0
        let gitUserName = try container.decodeIfPresent(String.self, forKey: .gitUserName) ?? ""
        let gitUserEmail = try container.decodeIfPresent(String.self, forKey: .gitUserEmail) ?? ""
        let editorFormatter = try container.decodeIfPresent(EditorFormatterPreference.self, forKey: .editorFormatter) ?? .auto
        let editorFormatOnSave = try container.decodeIfPresent(Bool.self, forKey: .editorFormatOnSave) ?? false
        let terminalOptionAsMetaKey = try container.decodeIfPresent(Bool.self, forKey: .terminalOptionAsMetaKey) ?? false
        let editorCopilotEnabled = try container.decodeIfPresent(Bool.self, forKey: .editorCopilotEnabled) ?? false
        let editorCopilotModel = try container.decodeIfPresent(String.self, forKey: .editorCopilotModel) ?? ""
        let editorCopilotDebounceMs = try container.decodeIfPresent(Int.self, forKey: .editorCopilotDebounceMs) ?? 350
        let editorCopilotBlockSensitiveFiles = try container.decodeIfPresent(Bool.self, forKey: .editorCopilotBlockSensitiveFiles) ?? true
        let editorInlineAIProviderID = try container.decodeIfPresent(String.self, forKey: .editorInlineAIProviderID) ?? ""
        let cloudAIDataConsentGranted = try container.decodeIfPresent(Bool.self, forKey: .cloudAIDataConsentGranted) ?? false
        let consentedCloudAIHosts = try container.decodeIfPresent([String].self, forKey: .consentedCloudAIHosts) ?? []

        self.init(
            appearanceMode: appearanceMode,
            keepAwakeDuringAgentRuns: keepAwake,
            terminalFont: terminalFont,
            terminalFontSize: terminalFontSize,
            editorFont: editorFont,
            editorFontSize: editorFontSize,
            defaultDevServerAllowLAN: allowLAN,
            ompStatuslineEnabled: statusline,
            ompShowThinkingBlocks: thinking,
            ompSessionWarnCostUSD: warnCost,
            ompSessionMaxCostUSD: maxCost,
            gitUserName: gitUserName,
            gitUserEmail: gitUserEmail,
            editorFormatter: editorFormatter,
            editorFormatOnSave: editorFormatOnSave,
            terminalOptionAsMetaKey: terminalOptionAsMetaKey,
            editorCopilotEnabled: editorCopilotEnabled,
            editorCopilotModel: editorCopilotModel,
            editorCopilotDebounceMs: editorCopilotDebounceMs,
            editorCopilotBlockSensitiveFiles: editorCopilotBlockSensitiveFiles,
            editorInlineAIProviderID: editorInlineAIProviderID,
            cloudAIDataConsentGranted: cloudAIDataConsentGranted,
            consentedCloudAIHosts: consentedCloudAIHosts
        )
    }

    public static func clampFontSize(_ value: Double, fallback: Double = 13.5) -> Double {
        clamp(value, to: fontSizeRange, fallback: fallback)
    }

    public static func clampSessionCostUSD(_ value: Double, fallback: Double = 5.0) -> Double {
        clamp(value, to: sessionCostRange, fallback: fallback)
    }

    public static func clampCopilotDebounceMs(_ value: Int, fallback: Int = 350) -> Int {
        _ = fallback
        return min(max(value, copilotDebounceRange.lowerBound), copilotDebounceRange.upperBound)
    }

    public static func sanitizeCopilotModel(_ raw: String, fallback: String = "") -> String {
        let strippedScalars = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let trimmed = String(String.UnicodeScalarView(strippedScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.isEmpty || lower == "auto" || lower == "gpt-41-copilot" || lower == "gpt-4o-copilot" {
            return fallback
        }
        return trimmed
    }

    public static func sanitizeConsentedCloudAIHosts(_ hosts: [String]) -> [String] {
        var unique = Set<String>()
        for host in hosts {
            let cleaned = sanitizeGitIdentityValue(host).lowercased()
            if !cleaned.isEmpty {
                unique.insert(cleaned)
            }
        }
        return unique.sorted()
    }

    /// Strips control characters (`\0`, `\r`, `\n`, etc.) and trims surrounding whitespace.
    public static func sanitizeGitIdentityValue(_ raw: String) -> String {
        let strippedScalars = raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(String.UnicodeScalarView(strippedScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func clamp(_ value: Double, to range: ClosedRange<Double>, fallback: Double) -> Double {
        guard !value.isNaN else {
            return min(max(fallback, range.lowerBound), range.upperBound)
        }
        return min(max(value, range.lowerBound), range.upperBound)
    }
}

/// Parsed SSH `known_hosts` record (`<host> <fingerprint>`).
public struct KnownHostEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(host)|\(fingerprint)" }
    public let host: String
    public let fingerprint: String

    public init(host: String, fingerprint: String) {
        self.host = host
        self.fingerprint = fingerprint
    }
}

/// Non-secret metadata for a user-configured remote MCP server (`http` or `sse`).
/// Optional auth header secrets are stored strictly in `KeychainStoring`.
public struct MCPServerRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let name: String
    public let transport: String
    public let url: String
    public let enabled: Bool
    public let isLANEndpoint: Bool
    public let allowPlaintextLAN: Bool
    public let authHeaderName: String?
    public let authHeaderKeychainTag: String?
    public let updatedAtMs: Int64

    public init(
        id: UUID = UUID(),
        name: String,
        transport: String,
        url: String,
        enabled: Bool = true,
        isLANEndpoint: Bool = false,
        allowPlaintextLAN: Bool = false,
        authHeaderName: String? = nil,
        authHeaderKeychainTag: String? = nil,
        updatedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.name = name
        self.transport = transport
        self.url = url
        self.enabled = enabled
        self.isLANEndpoint = isLANEndpoint
        self.allowPlaintextLAN = allowPlaintextLAN
        self.authHeaderName = authHeaderName
        self.authHeaderKeychainTag = authHeaderKeychainTag
        self.updatedAtMs = updatedAtMs
    }
}

/// Disk-usage summary for runtime caches and embedded PGlite databases.
public struct RuntimeCacheSummary: Codable, Sendable, Equatable {
    public let bunCacheBytes: Int64
    public let bunCacheFileCount: Int
    public let prebundledShimsBytes: Int64
    public let pgliteDataBytes: Int64
    public let pgliteDirectoryCount: Int

    public init(
        bunCacheBytes: Int64 = 0,
        bunCacheFileCount: Int = 0,
        prebundledShimsBytes: Int64 = 0,
        pgliteDataBytes: Int64 = 0,
        pgliteDirectoryCount: Int = 0
    ) {
        self.bunCacheBytes = bunCacheBytes
        self.bunCacheFileCount = bunCacheFileCount
        self.prebundledShimsBytes = prebundledShimsBytes
        self.pgliteDataBytes = pgliteDataBytes
        self.pgliteDirectoryCount = pgliteDirectoryCount
    }
}

/// Anonymized RTK compression summary embedded in diagnostics reports.
public struct DiagnosticsRTKSummary: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let commandsFiltered: Int
    public let rawChars: Int
    public let compressedChars: Int
    public let estimatedTokensSaved: Int
    public let savingsPercent: Double

    public init(
        enabled: Bool,
        commandsFiltered: Int,
        rawChars: Int,
        compressedChars: Int,
        estimatedTokensSaved: Int,
        savingsPercent: Double
    ) {
        self.enabled = enabled
        self.commandsFiltered = commandsFiltered
        self.rawChars = rawChars
        self.compressedChars = compressedChars
        self.estimatedTokensSaved = estimatedTokensSaved
        self.savingsPercent = savingsPercent
    }
}

/// Anonymized runtime diagnostics report strictly free of secrets, tokens, API keys, and local repo paths.
public struct DiagnosticsReportPayload: Codable, Sendable, Equatable {
    public let generatedAtISO8601: String
    public let appVersion: String
    public let osVersion: String
    public let physicalMemoryBytes: UInt64
    public let availableMemoryBytes: UInt64
    public let memoryTier: String
    public let activeHeavyWorkers: Int
    public let maxHeavyWorkers: Int
    public let queuedSessions: Int
    public let activeDevServerCount: Int
    public let totalJetsamExits: Int
    public let latestPeakMemoryBytes: UInt64
    public let latestAverageSuspendedBytes: UInt64
    public let rtkStats: DiagnosticsRTKSummary?
    public let networkAuditCount: Int
    public let recentNetworkAuditHosts: [String]

    public init(
        generatedAtISO8601: String,
        appVersion: String,
        osVersion: String,
        physicalMemoryBytes: UInt64,
        availableMemoryBytes: UInt64,
        memoryTier: String,
        activeHeavyWorkers: Int,
        maxHeavyWorkers: Int,
        queuedSessions: Int,
        activeDevServerCount: Int,
        totalJetsamExits: Int,
        latestPeakMemoryBytes: UInt64,
        latestAverageSuspendedBytes: UInt64,
        rtkStats: DiagnosticsRTKSummary?,
        networkAuditCount: Int,
        recentNetworkAuditHosts: [String]
    ) {
        self.generatedAtISO8601 = generatedAtISO8601
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.physicalMemoryBytes = physicalMemoryBytes
        self.availableMemoryBytes = availableMemoryBytes
        self.memoryTier = memoryTier
        self.activeHeavyWorkers = activeHeavyWorkers
        self.maxHeavyWorkers = maxHeavyWorkers
        self.queuedSessions = queuedSessions
        self.activeDevServerCount = activeDevServerCount
        self.totalJetsamExits = totalJetsamExits
        self.latestPeakMemoryBytes = latestPeakMemoryBytes
        self.latestAverageSuspendedBytes = latestAverageSuspendedBytes
        self.rtkStats = rtkStats
        self.networkAuditCount = networkAuditCount
        self.recentNetworkAuditHosts = recentNetworkAuditHosts
    }
}
