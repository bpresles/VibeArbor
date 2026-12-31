import Foundation

/// Thinking/reasoning effort level supported by `oh-my-pi` model role assignments and subagents.
public enum OmpThinkingLevel: String, Codable, Sendable, CaseIterable, Identifiable {
    case off
    case minimal
    case low
    case medium
    case high
    case xhigh
    case auto

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off:
            return "Off"
        case .minimal:
            return "Minimal"
        case .low:
            return "Low"
        case .medium:
            return "Medium"
        case .high:
            return "High"
        case .xhigh:
            return "Extra High"
        case .auto:
            return "Auto"
        }
    }
}

/// Built-in semantic model roles recognized by `oh-my-pi`.
public enum OmpBuiltInModelRole: String, Codable, Sendable, CaseIterable, Identifiable {
    case `default`
    case smol
    case slow
    case plan
    case commit
    case task
    case vision
    case tiny
    case memory
    case advisor

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .default:
            return "Default"
        case .smol:
            return "Smol"
        case .slow:
            return "Slow"
        case .plan:
            return "Plan"
        case .commit:
            return "Commit"
        case .task:
            return "Task"
        case .vision:
            return "Vision"
        case .tiny:
            return "Tiny"
        case .memory:
            return "Memory"
        case .advisor:
            return "Advisor"
        }
    }

    public var shortDescription: String {
        switch self {
        case .default:
            return "Primary interactive coding model"
        case .smol:
            return "Fast, low-cost model for quick lookups"
        case .slow:
            return "Deep reasoning model for complex analysis"
        case .plan:
            return "Architecture and planning phase model"
        case .commit:
            return "Git commit message generation model"
        case .task:
            return "Default model for spawned subagents"
        case .vision:
            return "Multimodal image and screenshot analysis"
        case .tiny:
            return "Ultra-fast model for summarization and titles"
        case .memory:
            return "Memory extraction and consolidation model"
        case .advisor:
            return "Second-opinion reviewer paired with subagents"
        }
    }
}

/// Assignment binding an `oh-my-pi` role name to a `provider/model` spec and optional thinking level.
public struct OmpModelRoleAssignment: Codable, Sendable, Equatable, Identifiable {
    public var id: String { role }

    public var role: String
    public var modelSpec: String
    public var thinkingLevel: OmpThinkingLevel?

    public init(
        role: String,
        modelSpec: String,
        thinkingLevel: OmpThinkingLevel? = nil
    ) {
        self.role = role.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelSpec = modelSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        self.thinkingLevel = thinkingLevel
    }

    /// Serializes as `"provider/model"` or `"provider/model:level"`.
    public var formattedValue: String {
        let trimmedSpec = modelSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSpec.isEmpty else { return "" }
        if let thinkingLevel {
            return "\(trimmedSpec):\(thinkingLevel.rawValue)"
        }
        return trimmedSpec
    }

    /// Parses a role value string while preserving colons inside model IDs
    /// (e.g. `ollama/llama3:8b:high` or `openrouter/deepseek/model:free`).
    public static func parse(role: String, value: String) -> OmpModelRoleAssignment {
        let cleanRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanValue.isEmpty else {
            return OmpModelRoleAssignment(role: cleanRole, modelSpec: "", thinkingLevel: nil)
        }

        if let colonIndex = cleanValue.lastIndex(of: ":") {
            let prefix = String(cleanValue[..<colonIndex])
            let suffix = String(cleanValue[cleanValue.index(after: colonIndex)...]).lowercased()
            if !prefix.isEmpty, let level = OmpThinkingLevel(rawValue: suffix) {
                return OmpModelRoleAssignment(
                    role: cleanRole,
                    modelSpec: prefix,
                    thinkingLevel: level
                )
            }
        }

        return OmpModelRoleAssignment(role: cleanRole, modelSpec: cleanValue, thinkingLevel: nil)
    }
}

/// Per-model capability, cost, and compaction threshold overrides stored in `models.yml` and `config.yml`.
public struct OmpModelOverride: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(providerKey)/\(modelID)" }

    public var providerKey: String
    public var modelID: String
    public var contextWindow: Int?
    public var maxTokens: Int?
    public var reasoning: Bool?
    public var inputCostPerMillion: Double?
    public var outputCostPerMillion: Double?
    public var cacheReadCostPerMillion: Double?
    public var cacheWriteCostPerMillion: Double?
    public var compactionThreshold: String?

    public init(
        providerKey: String,
        modelID: String,
        contextWindow: Int? = nil,
        maxTokens: Int? = nil,
        reasoning: Bool? = nil,
        inputCostPerMillion: Double? = nil,
        outputCostPerMillion: Double? = nil,
        cacheReadCostPerMillion: Double? = nil,
        cacheWriteCostPerMillion: Double? = nil,
        compactionThreshold: String? = nil
    ) {
        self.providerKey = providerKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.modelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.contextWindow = contextWindow
        self.maxTokens = maxTokens
        self.reasoning = reasoning
        self.inputCostPerMillion = inputCostPerMillion
        self.outputCostPerMillion = outputCostPerMillion
        self.cacheReadCostPerMillion = cacheReadCostPerMillion
        self.cacheWriteCostPerMillion = cacheWriteCostPerMillion
        self.compactionThreshold = compactionThreshold
    }

    /// Validates positive integer (`"400000"`), fixed trigger (`"f400000"` / `"F400000"`),
    /// or percentage in `(0, 100]` (`"80%"`, `"12.5%"`).
    public static func isValidCompactionThreshold(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if trimmed.hasSuffix("%") {
            let numberPart = String(trimmed.dropLast())
            guard isUnsignedDecimalLiteral(numberPart),
                  let percent = Double(numberPart),
                  percent.isFinite,
                  percent > 0,
                  percent <= 100
            else {
                return false
            }
            return true
        }

        if trimmed.first == "f" || trimmed.first == "F" {
            let digitsPart = String(trimmed.dropFirst())
            return isPositiveIntegerDigits(digitsPart)
        }

        return isPositiveIntegerDigits(trimmed)
    }

    private static func isPositiveIntegerDigits(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) else {
            return false
        }
        guard let intValue = Int(raw), intValue > 0 else {
            return false
        }
        return true
    }

    private static func isUnsignedDecimalLiteral(_ raw: String) -> Bool {
        guard !raw.isEmpty else { return false }
        var dotCount = 0
        var hasDigit = false
        for scalar in raw.unicodeScalars {
            if scalar.value >= 48 && scalar.value <= 57 {
                hasDigit = true
            } else if scalar == "." {
                dotCount += 1
                if dotCount > 1 { return false }
            } else {
                return false
            }
        }
        return hasDigit
    }
}

/// Subagent delegation policy declared in an agent Markdown frontmatter `spawns` field.
public enum OmpAgentSpawnsMode: Codable, Sendable, Equatable {
    case none
    case all
    case allowlist([String])
}

/// Custom subagent definition persisted in `agents/<slug>.md` plus `task` settings in `config.yml`.
public struct OmpCustomAgentSpec: Codable, Sendable, Equatable, Identifiable {
    public var id: String { slug }

    public var slug: String
    public var name: String
    public var description: String
    public var models: [String]
    public var thinkingLevel: OmpThinkingLevel?
    public var tools: [String]?
    public var spawnsMode: OmpAgentSpawnsMode
    public var memoryEnabled: Bool?
    public var softRequestBudget: Int?
    public var isDisabled: Bool
    public var systemPrompt: String

    public init(
        slug: String,
        name: String,
        description: String,
        models: [String] = [],
        thinkingLevel: OmpThinkingLevel? = nil,
        tools: [String]? = nil,
        spawnsMode: OmpAgentSpawnsMode = .none,
        memoryEnabled: Bool? = nil,
        softRequestBudget: Int? = nil,
        isDisabled: Bool = false,
        systemPrompt: String = ""
    ) {
        self.slug = slug
        self.name = name
        self.description = description
        self.models = models
        self.thinkingLevel = thinkingLevel
        self.tools = tools
        self.spawnsMode = spawnsMode
        self.memoryEnabled = memoryEnabled
        self.softRequestBudget = softRequestBudget
        self.isDisabled = isDisabled
        self.systemPrompt = systemPrompt
    }
}

/// Skill document persisted in `skills/<slug>/SKILL.md` (or read from flat `skills/<slug>.md`).
public struct OmpSkillDocument: Codable, Sendable, Equatable, Identifiable {
    public var id: String { slug }

    public var slug: String
    public var name: String
    public var description: String
    public var enabled: Bool
    public var body: String

    public init(
        slug: String,
        name: String,
        description: String,
        enabled: Bool = true,
        body: String = ""
    ) {
        self.slug = slug
        self.name = name
        self.description = description
        self.enabled = enabled
        self.body = body
    }
}

/// Slash-command prompt template persisted in `prompts/<slug>.md`.
public struct OmpPromptTemplateDocument: Codable, Sendable, Equatable, Identifiable {
    public var id: String { slug }

    public var slug: String
    public var description: String
    public var body: String

    public init(
        slug: String,
        description: String,
        body: String = ""
    ) {
        self.slug = slug
        self.description = description
        self.body = body
    }
}

/// Visual layout preset for the VibeArbor TUI statusline.
public enum OmpStatuslinePreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case pastelOpenRouter
    case compactIPadSplit
    case minimal
    case hidden

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .pastelOpenRouter:
            return "Pastel + OpenRouter"
        case .compactIPadSplit:
            return "Compact iPad Split"
        case .minimal:
            return "Minimal"
        case .hidden:
            return "Hidden"
        }
    }

    public var shortDescription: String {
        switch self {
        case .pastelOpenRouter:
            return "Full pastel pills with git branch, tokens, and OpenRouter quota"
        case .compactIPadSplit:
            return "Condensed pills tailored for narrow iPad split-view panes"
        case .minimal:
            return "Single-line model, context percentage, and active status only"
        case .hidden:
            return "Hide the bottom statusline bar"
        }
    }
}

/// Icon/glyph rendering preset for the `oh-my-pi` terminal UI.
public enum OmpSymbolPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case nerd
    case unicode
    case ascii

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .nerd:
            return "Nerd Font"
        case .unicode:
            return "Unicode"
        case .ascii:
            return "ASCII"
        }
    }
}

/// Composer chrome layout preset for the `oh-my-pi` terminal UI (`composer.shape`).
public enum OmpComposerShape: String, Codable, Sendable, CaseIterable, Identifiable {
    case band
    case box
    case claude
    case pi
    case borderless
    case rule
    case field
    case rail

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .band:
            return "Status Band (Default)"
        case .box:
            return "Rounded Box"
        case .claude:
            return "Claude Code"
        case .pi:
            return "Pi"
        case .borderless:
            return "Borderless"
        case .rule:
            return "Top Rule Dock"
        case .field:
            return "Compact Field"
        case .rail:
            return "Accent Rail"
        }
    }

    public var subtitle: String {
        switch self {
        case .band:
            return "Flush soft-capped status band above a curved prompt, no frame"
        case .box:
            return "Status line embedded in top border, compact 2-line prompt"
        case .claude:
            return "Full-width horizontal rules above and below, status line at bottom"
        case .pi:
            return "Framed horizontal rules with status line at bottom"
        case .borderless:
            return "Clean prompt glyph with status line at bottom, no box borders"
        case .rule:
            return "Single top rule with status docked onto it and below"
        case .field:
            return "Filled one-row field with accent end caps"
        case .rail:
            return "Filled one-row field anchored by a single accent rail"
        }
    }
}

/// TUI appearance, theme, symbol, thinking visibility, and budget settings.
public struct OmpTUIAppearanceConfig: Codable, Sendable, Equatable {
    public var statuslinePreset: OmpStatuslinePreset
    public var darkTheme: String
    public var lightTheme: String
    public var composerShape: OmpComposerShape
    public var symbolPreset: OmpSymbolPreset
    public var hideThinkingBlock: Bool
    public var sessionWarnCostUSD: Double?
    public var sessionMaxCostUSD: Double?
    public var openRouterWeeklyLimitUSD: Double?
    public var openRouterMonthlyLimitUSD: Double?

    public init(
        statuslinePreset: OmpStatuslinePreset = .pastelOpenRouter,
        darkTheme: String = "titanium",
        lightTheme: String = "light",
        composerShape: OmpComposerShape = .band,
        symbolPreset: OmpSymbolPreset = .nerd,
        hideThinkingBlock: Bool = false,
        sessionWarnCostUSD: Double? = nil,
        sessionMaxCostUSD: Double? = nil,
        openRouterWeeklyLimitUSD: Double? = nil,
        openRouterMonthlyLimitUSD: Double? = nil
    ) {
        self.statuslinePreset = statuslinePreset
        self.darkTheme = darkTheme
        self.lightTheme = lightTheme
        self.composerShape = composerShape
        self.symbolPreset = symbolPreset
        self.hideThinkingBlock = hideThinkingBlock
        self.sessionWarnCostUSD = sessionWarnCostUSD
        self.sessionMaxCostUSD = sessionMaxCostUSD
        self.openRouterWeeklyLimitUSD = openRouterWeeklyLimitUSD
        self.openRouterMonthlyLimitUSD = openRouterMonthlyLimitUSD
    }

    private enum CodingKeys: String, CodingKey {
        case statuslinePreset
        case darkTheme
        case lightTheme
        case composerShape
        case symbolPreset
        case hideThinkingBlock
        case sessionWarnCostUSD
        case sessionMaxCostUSD
        case openRouterWeeklyLimitUSD
        case openRouterMonthlyLimitUSD
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.statuslinePreset = try container.decode(OmpStatuslinePreset.self, forKey: .statuslinePreset)
        self.darkTheme = try container.decode(String.self, forKey: .darkTheme)
        self.lightTheme = try container.decode(String.self, forKey: .lightTheme)
        self.composerShape = try container.decodeIfPresent(OmpComposerShape.self, forKey: .composerShape) ?? .band
        self.symbolPreset = try container.decode(OmpSymbolPreset.self, forKey: .symbolPreset)
        self.hideThinkingBlock = try container.decode(Bool.self, forKey: .hideThinkingBlock)
        self.sessionWarnCostUSD = try container.decodeIfPresent(Double.self, forKey: .sessionWarnCostUSD)
        self.sessionMaxCostUSD = try container.decodeIfPresent(Double.self, forKey: .sessionMaxCostUSD)
        self.openRouterWeeklyLimitUSD = try container.decodeIfPresent(Double.self, forKey: .openRouterWeeklyLimitUSD)
        self.openRouterMonthlyLimitUSD = try container.decodeIfPresent(Double.self, forKey: .openRouterMonthlyLimitUSD)
    }
}

/// Target dimension matched by a custom `OmpApprovalRule`.
public enum OmpApprovalRuleScope: String, Codable, Sendable, CaseIterable, Identifiable {
    case tool
    case commandPrefix
    case domain

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .tool:
            return "Tool"
        case .commandPrefix:
            return "Command Prefix"
        case .domain:
            return "Domain"
        }
    }
}

/// Policy outcome enforced when an `OmpApprovalRule` matches.
public enum OmpApprovalRuleAction: String, Codable, Sendable, CaseIterable, Identifiable {
    case allow
    case ask
    case deny

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .allow:
            return "Allow"
        case .ask:
            return "Ask"
        case .deny:
            return "Deny"
        }
    }
}

/// User-defined approval rule evaluated by `ACPPermissionPolicy` after inviolable guards.
public struct OmpApprovalRule: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var scope: OmpApprovalRuleScope
    public var pattern: String
    public var action: OmpApprovalRuleAction
    public var enabled: Bool
    public var note: String

    public init(
        id: UUID = UUID(),
        scope: OmpApprovalRuleScope,
        pattern: String,
        action: OmpApprovalRuleAction,
        enabled: Bool = true,
        note: String = ""
    ) {
        self.id = id
        self.scope = scope
        self.pattern = pattern
        self.action = action
        self.enabled = enabled
        self.note = note
    }
}

/// VibeArbor-specific profile settings persisted in `vibearbor-profile.json` (never secrets).
public struct VibeArborOmpProfileExtension: Codable, Sendable, Equatable {
    public var statuslinePreset: OmpStatuslinePreset
    public var openRouterWeeklyLimitUSD: Double?
    public var openRouterMonthlyLimitUSD: Double?
    public var approvalRules: [OmpApprovalRule]

    public init(
        statuslinePreset: OmpStatuslinePreset = .pastelOpenRouter,
        openRouterWeeklyLimitUSD: Double? = nil,
        openRouterMonthlyLimitUSD: Double? = nil,
        approvalRules: [OmpApprovalRule] = []
    ) {
        self.statuslinePreset = statuslinePreset
        self.openRouterWeeklyLimitUSD = openRouterWeeklyLimitUSD
        self.openRouterMonthlyLimitUSD = openRouterMonthlyLimitUSD
        self.approvalRules = approvalRules
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.statuslinePreset = try container.decodeIfPresent(OmpStatuslinePreset.self, forKey: .statuslinePreset)
            ?? .pastelOpenRouter
        self.openRouterWeeklyLimitUSD = try container.decodeIfPresent(Double.self, forKey: .openRouterWeeklyLimitUSD)
        self.openRouterMonthlyLimitUSD = try container.decodeIfPresent(Double.self, forKey: .openRouterMonthlyLimitUSD)
        self.approvalRules = try container.decodeIfPresent([OmpApprovalRule].self, forKey: .approvalRules) ?? []
    }
}

/// Tool approval mode governing `oh-my-pi` default launch and `ACPPermissionPolicy` behavior.
public enum OmpApprovalMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case alwaysAsk = "always-ask"
    case alwaysAskCached = "always-ask-cached"
    case write = "write"
    case yolo = "yolo"

    public var id: String { rawValue }

    public static let defaultMode: OmpApprovalMode = .write

    public var displayName: String {
        switch self {
        case .alwaysAsk:
            return "Always ask"
        case .alwaysAskCached:
            return "Ask and remember"
        case .write:
            return "Write"
        case .yolo:
            return "Yolo"
        }
    }

    public var shortDescription: String {
        switch self {
        case .alwaysAsk:
            return "Auto-approve read-only tools; require confirmation for write and exec tools."
        case .alwaysAskCached:
            return "Ask before reading or writing a file, remembering the file or its folder for this session; require confirmation for exec tools."
        case .write:
            return "Auto-approve read-only and write tools; require confirmation for exec tools."
        case .yolo:
            return "Auto-approve read, write, and exec tools. Sandbox guards and custom Deny/Ask rules still apply."
        }
    }

    public var cliArguments: [String] {
        switch self {
        case .yolo:
            return ["--yolo"]
        case .alwaysAsk, .alwaysAskCached, .write:
            return ["--approval-mode", rawValue]
        }
    }

    public var launchCommandLine: String {
        "omp " + cliArguments.joined(separator: " ")
    }

    public enum OmpTUILaunchParseResult: Sendable, Equatable {
        case notTUILaunch
        case launch(approvalModeOverride: OmpApprovalMode?)
        case invalidUsage(message: String)
    }

    public struct OmpApprovalModeParseError: Error, Sendable, Equatable {
        public let message: String

        public init(message: String) {
            self.message = message
        }
    }

    private static let validModesDescription = "always-ask, always-ask-cached, write, yolo"
    private static let nonTUISubcommands: Set<String> = [
        "-h", "--help", "help",
        "-v", "--version", "version",
        "status",
        "-p", "--print", "ask",
    ]
    private static let shellOperators: [String] = [";", "&&", "||", "|", ">", "<"]

    public static func parseTUILaunchCommand(_ rawCommand: String) -> OmpTUILaunchParseResult {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .notTUILaunch }

        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.first == "omp" else { return .notTUILaunch }

        for token in tokens {
            if shellOperators.contains(where: { token.contains($0) }) {
                return .notTUILaunch
            }
        }

        var index = 1
        var hasTuiSubcommand = false
        if index < tokens.count {
            let second = tokens[index]
            if second == "tui" {
                hasTuiSubcommand = true
                index += 1
            } else if nonTUISubcommands.contains(second.lowercased()) {
                return .notTUILaunch
            }
        }

        let remaining = Array(tokens[index...])
        if remaining.isEmpty {
            return .launch(approvalModeOverride: nil)
        }

        if !hasTuiSubcommand {
            // Check whether approval mode flags precede a known non-TUI subcommand (e.g. `omp --yolo -p "hi"`).
            if case let .success((_, afterFlags)) = extractApprovalModeFlags(from: remaining),
               let firstNonFlag = afterFlags.first?.lowercased(),
               nonTUISubcommands.contains(firstNonFlag)
            {
                return .notTUILaunch
            }
        }

        var modeOverride: OmpApprovalMode?
        var i = 0
        while i < remaining.count {
            let token = remaining[i]
            if token == "--yolo" {
                modeOverride = .yolo
                i += 1
            } else if token == "--approval-mode" {
                i += 1
                guard i < remaining.count else {
                    return .invalidUsage(
                        message: "Missing value for --approval-mode. Valid modes: \(validModesDescription)."
                    )
                }
                let rawValue = remaining[i]
                guard let parsed = OmpApprovalMode(rawValue: rawValue.lowercased()) else {
                    return .invalidUsage(
                        message: "Invalid approval mode '\(rawValue)'. Valid modes: \(validModesDescription)."
                    )
                }
                modeOverride = parsed
                i += 1
            } else if token.hasPrefix("--approval-mode=") {
                let rawValue = String(token.dropFirst("--approval-mode=".count))
                guard !rawValue.isEmpty else {
                    return .invalidUsage(
                        message: "Missing value for --approval-mode. Valid modes: \(validModesDescription)."
                    )
                }
                guard let parsed = OmpApprovalMode(rawValue: rawValue.lowercased()) else {
                    return .invalidUsage(
                        message: "Invalid approval mode '\(rawValue)'. Valid modes: \(validModesDescription)."
                    )
                }
                modeOverride = parsed
                i += 1
            } else if hasTuiSubcommand || token.hasPrefix("--") || token.hasPrefix("-") {
                return .invalidUsage(
                    message: "Unknown option '\(token)' for 'omp\(hasTuiSubcommand ? " tui" : "")'. Usage: omp [tui] [--yolo | --approval-mode <\(validModesDescription)>]"
                )
            } else {
                return .notTUILaunch
            }
        }

        return .launch(approvalModeOverride: modeOverride)
    }

    public static func extractApprovalModeFlags(
        from args: [String]
    ) -> Result<(modeOverride: OmpApprovalMode?, remainingArgs: [String]), OmpApprovalModeParseError> {
        var modeOverride: OmpApprovalMode?
        var remaining: [String] = []
        var i = 0
        while i < args.count {
            let token = args[i]
            if token == "--yolo" {
                modeOverride = .yolo
                i += 1
            } else if token == "--approval-mode" {
                i += 1
                guard i < args.count else {
                    return .failure(
                        OmpApprovalModeParseError(
                            message: "Missing value for --approval-mode. Valid modes: \(validModesDescription)."
                        )
                    )
                }
                let rawValue = args[i]
                guard let parsed = OmpApprovalMode(rawValue: rawValue.lowercased()) else {
                    return .failure(
                        OmpApprovalModeParseError(
                            message: "Invalid approval mode '\(rawValue)'. Valid modes: \(validModesDescription)."
                        )
                    )
                }
                modeOverride = parsed
                i += 1
            } else if token.hasPrefix("--approval-mode=") {
                let rawValue = String(token.dropFirst("--approval-mode=".count))
                guard !rawValue.isEmpty else {
                    return .failure(
                        OmpApprovalModeParseError(
                            message: "Missing value for --approval-mode. Valid modes: \(validModesDescription)."
                        )
                    )
                }
                guard let parsed = OmpApprovalMode(rawValue: rawValue.lowercased()) else {
                    return .failure(
                        OmpApprovalModeParseError(
                            message: "Invalid approval mode '\(rawValue)'. Valid modes: \(validModesDescription)."
                        )
                    )
                }
                modeOverride = parsed
                i += 1
            } else {
                remaining.append(token)
                i += 1
            }
        }
        return .success((modeOverride: modeOverride, remainingArgs: remaining))
    }
}

/// Unified in-memory snapshot of all `oh-my-pi` configuration files under `<ompConfigRoot>/agent/`.
public struct OmpConfigurationSnapshot: Codable, Sendable, Equatable {
    public var modelRoles: [OmpModelRoleAssignment]
    public var enabledModels: [String]
    public var modelProviderOrder: [String]
    public var modelOverrides: [OmpModelOverride]
    public var agents: [OmpCustomAgentSpec]
    public var skills: [OmpSkillDocument]
    public var prompts: [OmpPromptTemplateDocument]
    public var appearance: OmpTUIAppearanceConfig
    public var approvalRules: [OmpApprovalRule]
    public var approvalMode: OmpApprovalMode

    public init(
        modelRoles: [OmpModelRoleAssignment] = [],
        enabledModels: [String] = [],
        modelProviderOrder: [String] = [],
        modelOverrides: [OmpModelOverride] = [],
        agents: [OmpCustomAgentSpec] = [],
        skills: [OmpSkillDocument] = [],
        prompts: [OmpPromptTemplateDocument] = [],
        appearance: OmpTUIAppearanceConfig = OmpTUIAppearanceConfig(),
        approvalRules: [OmpApprovalRule] = [],
        approvalMode: OmpApprovalMode = .defaultMode
    ) {
        self.modelRoles = modelRoles
        self.enabledModels = enabledModels
        self.modelProviderOrder = modelProviderOrder
        self.modelOverrides = modelOverrides
        self.agents = agents
        self.skills = skills
        self.prompts = prompts
        self.appearance = appearance
        self.approvalRules = approvalRules
        self.approvalMode = approvalMode
    }

    private enum CodingKeys: String, CodingKey {
        case modelRoles
        case enabledModels
        case modelProviderOrder
        case modelOverrides
        case agents
        case skills
        case prompts
        case appearance
        case approvalRules
        case approvalMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.modelRoles = try container.decode([OmpModelRoleAssignment].self, forKey: .modelRoles)
        self.enabledModels = try container.decode([String].self, forKey: .enabledModels)
        self.modelProviderOrder = try container.decode([String].self, forKey: .modelProviderOrder)
        self.modelOverrides = try container.decode([OmpModelOverride].self, forKey: .modelOverrides)
        self.agents = try container.decode([OmpCustomAgentSpec].self, forKey: .agents)
        self.skills = try container.decode([OmpSkillDocument].self, forKey: .skills)
        self.prompts = try container.decode([OmpPromptTemplateDocument].self, forKey: .prompts)
        self.appearance = try container.decode(OmpTUIAppearanceConfig.self, forKey: .appearance)
        self.approvalRules = try container.decode([OmpApprovalRule].self, forKey: .approvalRules)
        self.approvalMode = try container.decodeIfPresent(OmpApprovalMode.self, forKey: .approvalMode) ?? .defaultMode
    }
}

/// Dry-run preview / result summary for `.omp-profile.zip` export and import operations.
public struct OmpProfileArchivePreview: Codable, Sendable, Equatable {
    public var filePaths: [String]
    public var agentCount: Int
    public var skillCount: Int
    public var promptCount: Int
    public var hasConfigYml: Bool
    public var hasModelsYml: Bool
    public var hasVibeArborProfile: Bool
    public var scrubbedSecretsCount: Int
    public var totalUncompressedBytes: Int
    public var warnings: [String]

    public init(
        filePaths: [String] = [],
        agentCount: Int = 0,
        skillCount: Int = 0,
        promptCount: Int = 0,
        hasConfigYml: Bool = false,
        hasModelsYml: Bool = false,
        hasVibeArborProfile: Bool = false,
        scrubbedSecretsCount: Int = 0,
        totalUncompressedBytes: Int = 0,
        warnings: [String] = []
    ) {
        self.filePaths = filePaths
        self.agentCount = agentCount
        self.skillCount = skillCount
        self.promptCount = promptCount
        self.hasConfigYml = hasConfigYml
        self.hasModelsYml = hasModelsYml
        self.hasVibeArborProfile = hasVibeArborProfile
        self.scrubbedSecretsCount = scrubbedSecretsCount
        self.totalUncompressedBytes = totalUncompressedBytes
        self.warnings = warnings
    }
}

/// Workspace-level agent instruction document kind (`AGENTS.md` or `CLAUDE.md`).
public enum WorkspaceAgentsDocKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case agentsMD = "AGENTS.md"
    case claudeMD = "CLAUDE.md"

    public var id: String { rawValue }
}
