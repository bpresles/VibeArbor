import Darwin
import Foundation
import Testing
import VibeArborContracts
import zlib
@testable import VibeArborCore

// MARK: - Test Doubles & ZIP Helpers

private final class M11MockTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

    private let lock = NSLock()
    private let handler: Handler
    private var recordedRequests: [URLRequest] = []

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock {
            recordedRequests.append(request)
        }
        return try handler(request)
    }

    func requests() -> [URLRequest] {
        lock.withLock { recordedRequests }
    }
}

private struct M11ZipSpec {
    let path: String
    let content: Data
    let method: UInt16
    let flags: UInt16
    let posixMode: UInt32
    let overrideCRC: UInt32?
    let overrideUncompressedSize: UInt32?

    init(
        path: String,
        content: Data,
        method: UInt16 = 0,
        flags: UInt16 = 0x0800,
        posixMode: UInt32 = UInt32(S_IFREG | 0o644),
        overrideCRC: UInt32? = nil,
        overrideUncompressedSize: UInt32? = nil
    ) {
        self.path = path
        self.content = content
        self.method = method
        self.flags = flags
        self.posixMode = posixMode
        self.overrideCRC = overrideCRC
        self.overrideUncompressedSize = overrideUncompressedSize
    }
}

private func makeM11TempDir(prefix: String = "vibearbor-m11") throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func m11CRC32(_ data: Data) -> UInt32 {
    guard !data.isEmpty else {
        return UInt32(zlib.crc32(0, nil, 0) & 0xFFFF_FFFF)
    }
    let crc = data.withUnsafeBytes { raw in
        zlib.crc32(0, raw.bindMemory(to: UInt8.self).baseAddress, zlib.uInt(data.count))
    }
    return UInt32(crc & 0xFFFF_FFFF)
}

private func m11RawDeflate(_ data: Data) throws -> Data {
    if data.isEmpty { return Data() }
    var stream = z_stream()
    let initStatus = zlib.deflateInit2_(
        &stream,
        Z_DEFAULT_COMPRESSION,
        Z_DEFLATED,
        -MAX_WBITS,
        8,
        Z_DEFAULT_STRATEGY,
        zlib.zlibVersion(),
        Int32(MemoryLayout<z_stream>.size)
    )
    precondition(initStatus == Z_OK)
    defer { zlib.deflateEnd(&stream) }

    var output = Data()
    let chunkSize = 16_384
    var chunk = [UInt8](repeating: 0, count: chunkSize)
    data.withUnsafeBytes { rawIn in
        stream.next_in = UnsafeMutablePointer(mutating: rawIn.bindMemory(to: Bytef.self).baseAddress!)
        stream.avail_in = uInt(data.count)
        while true {
            let status: Int32 = chunk.withUnsafeMutableBytes { rawOut in
                stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress!
                stream.avail_out = uInt(chunkSize)
                return zlib.deflate(&stream, Z_FINISH)
            }
            let produced = chunkSize - Int(stream.avail_out)
            if produced > 0 {
                output.append(chunk, count: produced)
            }
            if status == Z_STREAM_END { break }
            precondition(status == Z_OK)
        }
    }
    return output
}

private func buildM11TestZIP(_ specs: [M11ZipSpec]) throws -> Data {
    func appendLE<T: FixedWidthInteger>(_ v: T, to data: inout Data) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    struct CD {
        let name: Data
        let method: UInt16
        let flags: UInt16
        let crc: UInt32
        let compressedSize: UInt32
        let uncompressedSize: UInt32
        let externalAttr: UInt32
        let localOffset: UInt32
    }

    var zip = Data()
    var cds: [CD] = []

    for spec in specs {
        let nameData = Data(spec.path.utf8)
        let payload: Data
        if spec.method == 8 {
            payload = try m11RawDeflate(spec.content)
        } else {
            payload = spec.content
        }
        let crc = spec.overrideCRC ?? m11CRC32(spec.content)
        let uncompSize = spec.overrideUncompressedSize ?? UInt32(spec.content.count)
        let compSize = UInt32(payload.count)
        let localOffset = UInt32(zip.count)

        appendLE(UInt32(0x0403_4B50), to: &zip)
        appendLE(UInt16(20), to: &zip)
        appendLE(spec.flags, to: &zip)
        appendLE(spec.method, to: &zip)
        appendLE(UInt16(0), to: &zip)
        appendLE(UInt16(0x5421), to: &zip)
        appendLE(crc, to: &zip)
        appendLE(compSize, to: &zip)
        appendLE(uncompSize, to: &zip)
        appendLE(UInt16(nameData.count), to: &zip)
        appendLE(UInt16(0), to: &zip)
        zip.append(nameData)
        zip.append(payload)

        cds.append(
            CD(
                name: nameData,
                method: spec.method,
                flags: spec.flags,
                crc: crc,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                externalAttr: spec.posixMode << 16,
                localOffset: localOffset
            )
        )
    }

    let cdOffset = UInt32(zip.count)
    var cdSize: UInt32 = 0
    for rec in cds {
        let start = zip.count
        appendLE(UInt32(0x0201_4B50), to: &zip)
        appendLE(UInt16(0x0314), to: &zip)
        appendLE(UInt16(20), to: &zip)
        appendLE(rec.flags, to: &zip)
        appendLE(rec.method, to: &zip)
        appendLE(UInt16(0), to: &zip)
        appendLE(UInt16(0x5421), to: &zip)
        appendLE(rec.crc, to: &zip)
        appendLE(rec.compressedSize, to: &zip)
        appendLE(rec.uncompressedSize, to: &zip)
        appendLE(UInt16(rec.name.count), to: &zip)
        appendLE(UInt16(0), to: &zip)
        appendLE(UInt16(0), to: &zip)
        appendLE(UInt16(0), to: &zip)
        appendLE(UInt16(0), to: &zip)
        appendLE(rec.externalAttr, to: &zip)
        appendLE(rec.localOffset, to: &zip)
        zip.append(rec.name)
        cdSize += UInt32(zip.count - start)
    }

    appendLE(UInt32(0x0605_4B50), to: &zip)
    appendLE(UInt16(0), to: &zip)
    appendLE(UInt16(0), to: &zip)
    appendLE(UInt16(cds.count), to: &zip)
    appendLE(UInt16(cds.count), to: &zip)
    appendLE(cdSize, to: &zip)
    appendLE(cdOffset, to: &zip)
    appendLE(UInt16(0), to: &zip)
    return zip
}

// MARK: - Suite

@Suite("M11.1 OMP Configuration, Policy, Catalog & Profile Archives")
struct M11OmpConfigTests {
    @Test("OmpModelRoleAssignment parses colons in model IDs and formats cleanly")
    func modelRoleParsingAndFormatting() {
        let withThinking = OmpModelRoleAssignment.parse(role: "plan", value: "ollama/llama3:8b:high")
        #expect(withThinking.role == "plan")
        #expect(withThinking.modelSpec == "ollama/llama3:8b")
        #expect(withThinking.thinkingLevel == .high)
        #expect(withThinking.formattedValue == "ollama/llama3:8b:high")

        let freeTag = OmpModelRoleAssignment.parse(role: "default", value: "openrouter/deepseek/model:free")
        #expect(freeTag.modelSpec == "openrouter/deepseek/model:free")
        #expect(freeTag.thinkingLevel == nil)
        #expect(freeTag.formattedValue == "openrouter/deepseek/model:free")

        let noColon = OmpModelRoleAssignment.parse(role: "smol", value: "anthropic/claude-haiku-4-5")
        #expect(noColon.modelSpec == "anthropic/claude-haiku-4-5")
        #expect(noColon.thinkingLevel == nil)
        #expect(noColon.formattedValue == "anthropic/claude-haiku-4-5")
    }

    @Test("OmpModelOverride.isValidCompactionThreshold validates integers, f-triggers, and percentages")
    func compactionThresholdValidation() {
        #expect(OmpModelOverride.isValidCompactionThreshold("400000"))
        #expect(OmpModelOverride.isValidCompactionThreshold("f400000"))
        #expect(OmpModelOverride.isValidCompactionThreshold("F250000"))
        #expect(OmpModelOverride.isValidCompactionThreshold("80%"))
        #expect(OmpModelOverride.isValidCompactionThreshold("12.5%"))
        #expect(OmpModelOverride.isValidCompactionThreshold("100%"))

        #expect(!OmpModelOverride.isValidCompactionThreshold(""))
        #expect(!OmpModelOverride.isValidCompactionThreshold("0"))
        #expect(!OmpModelOverride.isValidCompactionThreshold("0%"))
        #expect(!OmpModelOverride.isValidCompactionThreshold("101%"))
        #expect(!OmpModelOverride.isValidCompactionThreshold("-5"))
        #expect(!OmpModelOverride.isValidCompactionThreshold("-5%"))
        #expect(!OmpModelOverride.isValidCompactionThreshold("f0"))
        #expect(!OmpModelOverride.isValidCompactionThreshold("f-10"))
        #expect(!OmpModelOverride.isValidCompactionThreshold("abc"))
    }

    @Test("OmpConfigurationStore round-trips config.yml, models.yml, vibearbor-profile.json and preserves unknown YAML sections")
    func configurationStoreRoundTripAndUnknownPreservation() throws {
        let root = try makeM11TempDir(prefix: "m11-store")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = OmpConfigurationStore(ompConfigRoot: root)
        let agentDir = try store.ensureAgentDirectory()

        // Seed unknown Mac YAML sections plus an existing compaction subkey.
        let initialConfig = """
        # Mac user config
        mcp:
          github:
            command: npx
            args:
              - "-y"
              - "@modelcontextprotocol/server-github"

        customMacSection:
          featureFlag: true
          notes: "keep: me # intact"

        compaction:
          enabled: true
        """
        try Data(initialConfig.utf8).write(to: agentDir.appendingPathComponent("config.yml"), options: .atomic)

        try store.saveModelRolesAndFilters(
            modelRoles: [
                OmpModelRoleAssignment(role: "default", modelSpec: "anthropic/claude-sonnet-4-5", thinkingLevel: .medium),
                OmpModelRoleAssignment(role: "plan", modelSpec: "ollama/llama3:8b", thinkingLevel: .high),
                OmpModelRoleAssignment(role: "smol", modelSpec: "openrouter/deepseek/model:free", thinkingLevel: nil),
            ],
            enabledModels: ["anthropic/claude-sonnet-4-5", "ollama/llama3:8b"],
            modelProviderOrder: ["anthropic", "openrouter", "ollama"]
        )

        try store.saveModelOverrides([
            OmpModelOverride(
                providerKey: "ollama",
                modelID: "llama3:8b",
                contextWindow: 131_072,
                maxTokens: 16_384,
                reasoning: true,
                inputCostPerMillion: 0.15,
                outputCostPerMillion: 0.60,
                cacheReadCostPerMillion: 0.05,
                cacheWriteCostPerMillion: 0.20,
                compactionThreshold: "80%"
            ),
        ])

        try store.saveAppearance(
            OmpTUIAppearanceConfig(
                statuslinePreset: .compactIPadSplit,
                darkTheme: "titanium:pro #1",
                lightTheme: "true",
                symbolPreset: .unicode,
                hideThinkingBlock: true,
                sessionWarnCostUSD: 30.0,
                sessionMaxCostUSD: 15.0, // Should clamp warn <= max (15.0)
                openRouterWeeklyLimitUSD: 50.0,
                openRouterMonthlyLimitUSD: 200.0
            )
        )

        let rule = OmpApprovalRule(
            scope: .domain,
            pattern: "*.swift.org",
            action: .allow,
            enabled: true,
            note: "Swift docs"
        )
        try store.saveApprovalRules([rule])

        let snapshot = try store.loadSnapshot()
        #expect(snapshot.modelRoles.count == 3)
        #expect(snapshot.modelRoles.first(where: { $0.role == "plan" })?.modelSpec == "ollama/llama3:8b")
        #expect(snapshot.modelRoles.first(where: { $0.role == "plan" })?.thinkingLevel == .high)
        #expect(snapshot.modelRoles.first(where: { $0.role == "smol" })?.modelSpec == "openrouter/deepseek/model:free")
        #expect(snapshot.enabledModels == ["anthropic/claude-sonnet-4-5", "ollama/llama3:8b"])
        #expect(snapshot.modelProviderOrder == ["anthropic", "openrouter", "ollama"])
        #expect(snapshot.modelOverrides.count == 1)
        #expect(snapshot.modelOverrides[0].contextWindow == 131_072)
        #expect(snapshot.modelOverrides[0].compactionThreshold == "80%")
        #expect(snapshot.appearance.statuslinePreset == .compactIPadSplit)
        #expect(snapshot.appearance.darkTheme == "titanium:pro #1")
        #expect(snapshot.appearance.lightTheme == "true")
        #expect(snapshot.appearance.symbolPreset == .unicode)
        #expect(snapshot.appearance.hideThinkingBlock == true)
        #expect(snapshot.appearance.sessionWarnCostUSD == 15.0)
        #expect(snapshot.appearance.sessionMaxCostUSD == 15.0)
        #expect(snapshot.appearance.openRouterWeeklyLimitUSD == 50.0)
        #expect(snapshot.appearance.openRouterMonthlyLimitUSD == 200.0)
        #expect(snapshot.approvalRules == [rule])

        let rawConfig = try String(contentsOf: agentDir.appendingPathComponent("config.yml"), encoding: .utf8)
        #expect(rawConfig.contains("mcp:"))
        #expect(rawConfig.contains("@modelcontextprotocol/server-github"))
        #expect(rawConfig.contains("customMacSection:"))
        #expect(rawConfig.contains("enabled: true"))
        #expect(rawConfig.contains("modelThresholds:"))

        // Zero or nil session cost caps MUST be omitted from config.yml (CostGate cap === 0 pitfall).
        try store.saveAppearance(
            OmpTUIAppearanceConfig(
                statuslinePreset: .pastelOpenRouter,
                darkTheme: "titanium",
                lightTheme: "light",
                symbolPreset: .nerd,
                hideThinkingBlock: false,
                sessionWarnCostUSD: 0.0,
                sessionMaxCostUSD: 0.0
            )
        )
        let rawAfterZeroCaps = try String(contentsOf: agentDir.appendingPathComponent("config.yml"), encoding: .utf8)
        #expect(!rawAfterZeroCaps.contains("warnCost"))
        #expect(!rawAfterZeroCaps.contains("maxCost"))
    }

    @Test("OmpConfigurationStore safe YAML escaping handles colons, hashes, quotes, booleans, nulls, and newlines")
    func yamlEscapingEdgeCases() throws {
        let root = try makeM11TempDir(prefix: "m11-yaml")
        defer { try? FileManager.default.removeItem(at: root) }

        // Direct YAML codec round-trip preserves leading/trailing spaces, brackets, braces, keywords, quotes, newlines.
        let specialStrings = [
            "  leading and trailing  ",
            "colons: here # and hash",
            "\"double\" and 'single' quotes",
            "true",
            "false",
            "null",
            "yes",
            "no",
            "~",
            "[bracketed]",
            "{braced: true}",
            "line1\nline2",
        ]
        let node = OmpYAMLNode.mapping(specialStrings.enumerated().map { idx, val in
            ("key_\(idx):x", OmpYAMLNode.string(val))
        })
        let serialized = OmpYAMLCodec.serialize(node)
        let reparsed = try OmpYAMLCodec.parse(serialized)
        #expect(reparsed == node)

        // End-to-end store round-trip
        let store = OmpConfigurationStore(ompConfigRoot: root)
        try store.saveAppearance(
            OmpTUIAppearanceConfig(
                darkTheme: "spaced: #hash \"quote\" 'single' true null yes no ~ \nline2",
                lightTheme: "false"
            )
        )
        let loaded = try store.loadSnapshot()
        #expect(loaded.appearance.darkTheme == "spaced: #hash \"quote\" 'single' true null yes no ~ \nline2")
        #expect(loaded.appearance.lightTheme == "false")
    }

    @Test("OmpConfigurationStore agents, skills, prompts validation, task sync, and templates")
    func agentsSkillsPromptsValidationAndSync() throws {
        let root = try makeM11TempDir(prefix: "m11-entities")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = OmpConfigurationStore(ompConfigRoot: root)
        let agentDir = try store.ensureAgentDirectory()

        #expect(OmpConfigurationStore.builtInAgentTemplates.count == 4)
        #expect(Set(OmpConfigurationStore.builtInAgentTemplates.map(\.slug)) == [
            "software-architect", "senior-dev", "code-reviewer", "scout",
        ])

        // Reject reserved sentinel agent names "main" and "sub".
        #expect(throws: OmpConfigError.reservedAgentName("main")) {
            try store.saveAgent(OmpCustomAgentSpec(slug: "main", name: "main", description: "bad"))
        }
        #expect(throws: OmpConfigError.reservedAgentName("SUB")) {
            try store.saveAgent(OmpCustomAgentSpec(slug: "SUB", name: "sub", description: "bad"))
        }
        #expect(throws: OmpConfigError.self) {
            try store.saveAgent(OmpCustomAgentSpec(slug: "../evil", name: "evil", description: "bad"))
        }

        // Save valid agent with budget and disabled flag -> must live in config.yml, NOT frontmatter.
        var architect = OmpConfigurationStore.builtInAgentTemplates[0]
        architect.softRequestBudget = 120
        architect.isDisabled = true
        architect.spawnsMode = .allowlist(["scout"])
        try store.saveAgent(architect)

        let agentFileText = try String(
            contentsOf: agentDir.appendingPathComponent("agents/software-architect.md"),
            encoding: .utf8
        )
        #expect(!agentFileText.contains("agentSoftRequestBudget"))
        #expect(!agentFileText.contains("disabledAgents"))

        let configText = try String(contentsOf: agentDir.appendingPathComponent("config.yml"), encoding: .utf8)
        #expect(configText.contains("agentSoftRequestBudget:"))
        #expect(configText.contains("software-architect: 120"))
        #expect(configText.contains("disabledAgents:"))

        // Reject skill with empty description or slash/backslash in name.
        #expect(throws: OmpConfigError.missingRequiredField("description")) {
            try store.saveSkill(OmpSkillDocument(slug: "my-skill", name: "My Skill", description: "  "))
        }
        #expect(throws: OmpConfigError.invalidFieldValue(field: "name", value: "bad/name")) {
            try store.saveSkill(OmpSkillDocument(slug: "my-skill", name: "bad/name", description: "desc"))
        }

        try store.saveSkill(OmpConfigurationStore.starterSkillTemplates[0])

        // Also place a legacy flat skills/<slug>.md imported from macOS.
        let skillsDir = agentDir.appendingPathComponent("skills", isDirectory: true)
        let flatSkill = """
        ---
        name: mac-flat-skill
        description: Imported flat skill from macOS
        ---

        Follow flat skill rules.
        """
        try Data(flatSkill.utf8).write(to: skillsDir.appendingPathComponent("mac-flat-skill.md"), options: .atomic)

        try store.savePrompt(OmpConfigurationStore.starterPromptTemplates[0])

        let snap = try store.loadSnapshot()
        #expect(snap.agents.count == 1)
        #expect(snap.agents[0].softRequestBudget == 120)
        #expect(snap.agents[0].isDisabled == true)
        #expect(snap.agents[0].spawnsMode == .allowlist(["scout"]))
        #expect(snap.skills.map(\.slug) == ["mac-flat-skill", "web-ui-accessibility"])
        #expect(snap.prompts.count == 1)
        #expect(snap.prompts[0].slug == "review-pr")

        // JS config sync payload with AppSettingsSnapshot (0 cost omitted as NSNull).
        let appPrefs = AppSettingsSnapshot(
            ompStatuslineEnabled: false,
            ompShowThinkingBlocks: false,
            ompSessionWarnCostUSD: 0.0,
            ompSessionMaxCostUSD: 0.0
        )
        let payload = store.buildJSConfigSyncPayload(appPreferences: appPrefs, reloadDiscovery: true)
        #expect(JSONSerialization.isValidJSONObject(payload))
        #expect(payload["hideThinkingBlock"] as? Bool == true)
        #expect(payload["reloadDiscovery"] as? Bool == true)
        #expect(payload["sessionWarnCost"] is NSNull)
        #expect(payload["sessionMaxCost"] is NSNull)
        let statusline = payload["statusline"] as? [String: Any]
        #expect(statusline?["enabled"] as? Bool == false)
        let budgets = payload["agentSoftRequestBudget"] as? [String: Int]
        #expect(budgets?["software-architect"] == 120)
        #expect(payload["disabledAgents"] as? [String] == ["software-architect"])
    }

    @Test("WorkspaceAgentsDocStore reads/writes AGENTS.md & CLAUDE.md and rejects symlink leaves")
    func workspaceAgentsDocStoreSecurityAndTemplates() throws {
        let root = try makeM11TempDir(prefix: "m11-docs")
        defer { try? FileManager.default.removeItem(at: root) }

        let worktree = root.appendingPathComponent("wt", isDirectory: true)
        let outside = root.appendingPathComponent("outside-secret.txt", isDirectory: false)
        let dbDir = root.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside)

        #expect(WorkspaceAgentsDocStore.templates.count == 3)

        let docStore = WorkspaceAgentsDocStore(protectedDBURL: dbDir)
        let templateContent = WorkspaceAgentsDocStore.templates[0].content
        try docStore.saveDocument(kind: .agentsMD, content: templateContent, worktreeRoot: worktree.path)
        #expect(docStore.documentExists(kind: .agentsMD, worktreeRoot: worktree.path))
        #expect(try docStore.loadDocument(kind: .agentsMD, worktreeRoot: worktree.path) == templateContent)

        // Create symlink CLAUDE.md -> outside-secret.txt and verify both load & save reject it.
        let symlinkClaude = worktree.appendingPathComponent("CLAUDE.md", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkClaude, withDestinationURL: outside)

        #expect(throws: OmpConfigError.self) {
            _ = try docStore.loadDocument(kind: .claudeMD, worktreeRoot: worktree.path)
        }
        #expect(throws: OmpConfigError.self) {
            try docStore.saveDocument(kind: .claudeMD, content: "overwrite", worktreeRoot: worktree.path)
        }
        #expect(try String(contentsOf: outside, encoding: .utf8) == "secret")
    }

    @Test("ACPPermissionPolicy enforces OmpApprovalRule precedence, chained shell safety, domain wildcards, and inviolable guards")
    func approvalRulesPolicyEvaluation() throws {
        let root = try makeM11TempDir(prefix: "m11-policy")
        defer { try? FileManager.default.removeItem(at: root) }

        let worktree = root.appendingPathComponent("repo", isDirectory: true)
        let dbDir = root.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)

        let policy = ACPPermissionPolicy(protectedDBURL: dbDir)
        policy.setCustomRules([
            OmpApprovalRule(scope: .tool, pattern: "read", action: .allow),
            OmpApprovalRule(scope: .tool, pattern: "write", action: .ask),
            OmpApprovalRule(scope: .tool, pattern: "edit", action: .deny),
            OmpApprovalRule(scope: .commandPrefix, pattern: "echo", action: .allow),
            OmpApprovalRule(scope: .commandPrefix, pattern: "python3", action: .allow),
            OmpApprovalRule(scope: .commandPrefix, pattern: "python3 dangerous.py", action: .deny),
            OmpApprovalRule(scope: .domain, pattern: "*.swift.org", action: .allow),
            OmpApprovalRule(scope: .domain, pattern: ".example.com", action: .ask),
            OmpApprovalRule(scope: .domain, pattern: "blocked.swift.org", action: .deny),
        ])

        // 1. Precedence & tool aliases
        #expect(policy.evaluate(
            ACPActionDescriptor(toolKind: .writeFile, targetPath: "src/app.swift"),
            worktreeRoot: worktree.path
        ).decision != .autoApprove)
        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .editFileHashline, targetPath: "src/app.swift"),
            worktreeRoot: worktree.path
        ).decision { } else {
            Issue.record("Expected .editFileHashline to be denied by custom rule")
        }

        // 2. CommandPrefix allow + deny precedence + chained command safety
        #expect(policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "python3 safe.py"),
            worktreeRoot: worktree.path
        ).decision == .autoApprove)

        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "python3 dangerous.py --now"),
            worktreeRoot: worktree.path
        ).decision { } else {
            Issue.record("Expected deny rule to beat allow rule on python3 dangerous.py")
        }

        let chainedEval = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "echo ok && rm -rf /"),
            worktreeRoot: worktree.path
        )
        #expect(chainedEval.decision != .autoApprove)

        // 3. Domain wildcards: *.swift.org vs evil-swift.org vs apex swift.org, and deny > allow
        #expect(policy.evaluate(
            ACPActionDescriptor(toolKind: .webFetch, host: "docs.swift.org"),
            worktreeRoot: worktree.path
        ).decision == .autoApprove)

        #expect(policy.evaluate(
            ACPActionDescriptor(toolKind: .webFetch, host: "evil-swift.org"),
            worktreeRoot: worktree.path
        ).decision != .autoApprove)

        #expect(policy.evaluate(
            ACPActionDescriptor(toolKind: .webFetch, host: "swift.org"),
            worktreeRoot: worktree.path
        ).decision != .autoApprove)

        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .webFetch, host: "blocked.swift.org"),
            worktreeRoot: worktree.path
        ).decision { } else {
            Issue.record("Expected blocked.swift.org deny rule to beat *.swift.org allow rule")
        }

        if case .requireUserConfirmation = policy.evaluate(
            ACPActionDescriptor(toolKind: .webFetch, host: "example.com"),
            worktreeRoot: worktree.path
        ).decision { } else {
            Issue.record("Expected .example.com rule to match apex example.com")
        }

        // 4. Inviolable guards: .allow NEVER bypasses .env, protectedDBURL, or outside worktree!
        if case .requireUserConfirmation = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: ".env"),
            worktreeRoot: worktree.path
        ).decision { } else {
            Issue.record("Expected .env to require confirmation even with read=allow")
        }

        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: dbDir.appendingPathComponent("state.sqlite").path),
            worktreeRoot: worktree.path
        ).decision { } else {
            Issue.record("Expected protectedDBURL to always deny")
        }

        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: "../outside.txt"),
            worktreeRoot: worktree.path
        ).decision { } else {
            Issue.record("Expected outside-worktree path to always deny")
        }
    }

    @Test("ProviderModelCatalogService enriches Ollama /api/tags with /api/show (capped at 12, graceful on errors)")
    func ollamaShowEnrichment() async throws {
        let root = try makeM11TempDir(prefix: "m11-ollama")
        defer { try? FileManager.default.removeItem(at: root) }

        let modelsList: [[String: Any]] = (1...14).map { idx in
            ["name": "model-\(idx):latest"]
        }
        let tagsData = try JSONSerialization.data(withJSONObject: ["models": modelsList])

        let transport = M11MockTransport { request in
            let url = request.url!
            if url.path.hasSuffix("/v1/models") {
                return (
                    Data("{\"error\":\"not supported\"}".utf8),
                    HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                )
            }
            if url.path == "/api/tags" {
                return (
                    tagsData,
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                )
            }
            if url.path == "/api/show" {
                let bodyObj = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                let name = bodyObj?["name"] as? String ?? ""
                if name == "model-1:latest" {
                    let payload: [String: Any] = [
                        "model_info": ["llama.context_length": 131_072]
                    ]
                    return (
                        try JSONSerialization.data(withJSONObject: payload),
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                    )
                }
                if name == "model-2:latest" {
                    let payload: [String: Any] = [
                        "parameters": "temperature 0.2\nnum_ctx 65536\n"
                    ]
                    return (
                        try JSONSerialization.data(withJSONObject: payload),
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                    )
                }
                // Simulate failure on model-3..12 -> must not fail catalog fetch.
                return (
                    Data("{\"error\":\"show failed\"}".utf8),
                    HTTPURLResponse(url: url, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: nil)!
                )
            }
            fatalError("Unexpected URL: \(url)")
        }

        let service = ProviderModelCatalogService(
            transport: transport,
            cacheFileURL: root.appendingPathComponent("catalogs.json")
        )
        let provider = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Local Ollama",
            baseURL: "http://mac-studio.local:11434/v1",
            isLANEndpoint: true,
            keychainTag: "test.ollama",
            allowPlaintextLAN: true
        )

        let discovered = try await service.fetchModels(for: provider, apiKey: "lan-secret-token")
        #expect(discovered.count == 14)
        #expect(discovered.first(where: { $0.id == "model-1:latest" })?.contextWindow == 131_072)
        #expect(discovered.first(where: { $0.id == "model-2:latest" })?.contextWindow == 65_536)
        #expect(discovered.first(where: { $0.id == "model-3:latest" })?.contextWindow == nil)

        let showRequests = transport.requests().filter { $0.url?.path == "/api/show" }
        #expect(showRequests.count == 12)
        #expect(showRequests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer lan-secret-token" })
    }

    @Test("OmpProfileArchiveService exports with secret scrubbing and imports Deflate archives with Mac prefix & security checks")
    func profileArchiveExportImportAndSecurity() throws {
        let root = try makeM11TempDir(prefix: "m11-archive")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Secret scrubbing unit test
        let dirtyYAML = """
        providers:
          anthropic:
            apiKey: sk-ant-api03-1234567890abcdef
            headers:
              Authorization: Bearer secret-bearer-token-999
              X-Custom-Keep: "ok"
            modelOverrides:
              claude-sonnet-4-5:
                maxTokens: 8192
          github:
            token: ghp_1234567890abcdefghij
            note: "inline AIzaSyD1234567890abcd"
        """
        let (scrubbedYAML, scrubbedHits) = OmpProfileArchiveService.scrubSecrets(inYAML: dirtyYAML)
        #expect(scrubbedHits >= 4)
        #expect(!scrubbedYAML.contains("sk-ant-api03"))
        #expect(!scrubbedYAML.contains("secret-bearer-token-999"))
        #expect(!scrubbedYAML.contains("ghp_1234567890abcdefghij"))
        #expect(!scrubbedYAML.contains("AIzaSyD1234567890abcd"))
        #expect(scrubbedYAML.contains("X-Custom-Keep"))
        #expect(scrubbedYAML.contains("maxTokens: 8192"))

        // 2. Export & re-import Store (Method 0)
        let storeA = OmpConfigurationStore(ompConfigRoot: root.appendingPathComponent("omp-a"))
        try storeA.saveModelRolesAndFilters(
            modelRoles: [OmpModelRoleAssignment(role: "default", modelSpec: "anthropic/claude-sonnet-4-5")],
            enabledModels: ["anthropic/claude-sonnet-4-5"],
            modelProviderOrder: ["anthropic"]
        )
        try storeA.saveAgent(OmpConfigurationStore.builtInAgentTemplates[3]) // scout
        try storeA.saveSkill(OmpConfigurationStore.starterSkillTemplates[0])
        try storeA.savePrompt(OmpConfigurationStore.starterPromptTemplates[0])
        try storeA.saveAppearance(OmpTUIAppearanceConfig(statuslinePreset: .minimal))

        let service = OmpProfileArchiveService()
        let (exportedURL, exportPreview) = try service.exportProfileArchive(
            from: storeA,
            outputDirectory: root.appendingPathComponent("out")
        )
        #expect(exportPreview.hasConfigYml)
        #expect(exportPreview.hasVibeArborProfile)
        #expect(exportPreview.agentCount == 1)
        #expect(exportPreview.skillCount == 1)
        #expect(exportPreview.promptCount == 1)

        // 3. Import Deflate (Method 8) archive with `.omp/agent/` Mac prefix and disallowed files
        let macConfigYML = """
        modelRoles:
          default: openrouter/anthropic/claude-sonnet-4.5
        apiKey: sk-secret-should-be-scrubbed-on-import
        """
        let macAgentMD = """
        ---
        name: scout
        description: Fast code scout
        ---

        Inspect files quickly.
        """
        let macZipData = try buildM11TestZIP([
            M11ZipSpec(path: ".omp/agent/config.yml", content: Data(macConfigYML.utf8), method: 8),
            M11ZipSpec(path: ".omp/agent/agents/scout.md", content: Data(macAgentMD.utf8), method: 8),
            M11ZipSpec(path: ".omp/agent/.env", content: Data("API_KEY=leak".utf8), method: 8),
            M11ZipSpec(path: ".omp/agent/sessions/foo.jsonl", content: Data("{}".utf8), method: 8),
            M11ZipSpec(path: ".omp/agent/agent.db", content: Data("sqlite".utf8), method: 8),
        ])
        let macZipURL = root.appendingPathComponent("mac-deflate.omp-profile.zip")
        try macZipData.write(to: macZipURL)

        let storeB = OmpConfigurationStore(ompConfigRoot: root.appendingPathComponent("omp-b"))
        let importPreview = try service.importProfileArchive(archiveURL: macZipURL, into: storeB)
        #expect(importPreview.hasConfigYml)
        #expect(importPreview.agentCount == 1)
        #expect(importPreview.scrubbedSecretsCount == 1)
        #expect(importPreview.warnings.count == 3)
        #expect(!FileManager.default.fileExists(atPath: storeB.agentDirectory.appendingPathComponent(".env").path))
        #expect(!FileManager.default.fileExists(atPath: storeB.agentDirectory.appendingPathComponent("agent.db").path))
        let importedSnap = try storeB.loadSnapshot()
        #expect(importedSnap.modelRoles.first?.modelSpec == "openrouter/anthropic/claude-sonnet-4.5")
        #expect(importedSnap.agents.map(\.slug) == ["scout"])

        // 4. Also verify exported Store archive re-imports cleanly.
        let storeC = OmpConfigurationStore(ompConfigRoot: root.appendingPathComponent("omp-c"))
        let reimportPreview = try service.importProfileArchive(archiveURL: exportedURL, into: storeC)
        #expect(reimportPreview.agentCount == 1)
        #expect(reimportPreview.skillCount == 1)
        #expect(reimportPreview.promptCount == 1)

        // 5. Security rejections: zip-slip, symlink entry, encrypted entry, bad CRC, zip bomb
        let zipSlipURL = root.appendingPathComponent("slip.zip")
        try buildM11TestZIP([M11ZipSpec(path: "../evil.yml", content: Data("x: 1".utf8))]).write(to: zipSlipURL)
        #expect(throws: OmpProfileArchiveError.zipSlipRejected("../evil.yml")) {
            _ = try service.previewProfileArchive(archiveURL: zipSlipURL)
        }

        let symlinkURL = root.appendingPathComponent("symlink.zip")
        try buildM11TestZIP([
            M11ZipSpec(path: "config.yml", content: Data("/etc/passwd".utf8), posixMode: UInt32(S_IFLNK | 0o777)),
        ]).write(to: symlinkURL)
        #expect(throws: OmpProfileArchiveError.symlinkEntryRejected("config.yml")) {
            _ = try service.previewProfileArchive(archiveURL: symlinkURL)
        }

        let encryptedURL = root.appendingPathComponent("encrypted.zip")
        try buildM11TestZIP([
            M11ZipSpec(path: "config.yml", content: Data("x: 1".utf8), flags: 0x0801),
        ]).write(to: encryptedURL)
        #expect(throws: OmpProfileArchiveError.encryptedEntryRejected("config.yml")) {
            _ = try service.previewProfileArchive(archiveURL: encryptedURL)
        }

        let badCRCURL = root.appendingPathComponent("badcrc.zip")
        try buildM11TestZIP([
            M11ZipSpec(path: "config.yml", content: Data("x: 1".utf8), overrideCRC: 0xDEAD_BEEF),
        ]).write(to: badCRCURL)
        #expect(throws: OmpProfileArchiveError.crcMismatch(path: "config.yml")) {
            _ = try service.previewProfileArchive(archiveURL: badCRCURL)
        }

        // Zip bomb: deflate stream expands beyond 512 KiB even though header lies about uncompressedSize.
        let oversizedPayload = Data(repeating: 0x41, count: OmpProfileArchiveService.maxSingleFileBytes + 4096)
        let bombURL = root.appendingPathComponent("bomb.zip")
        try buildM11TestZIP([
            M11ZipSpec(
                path: "config.yml",
                content: oversizedPayload,
                method: 8,
                overrideUncompressedSize: 100
            ),
        ]).write(to: bombURL)
        #expect(throws: OmpProfileArchiveError.self) {
            _ = try service.previewProfileArchive(archiveURL: bombURL)
        }
    }

    @Test("OmpConfigurationStore delete operations clean up config.yml task sync and validate overrides")
    func deleteEntitiesAndOverrideValidation() throws {
        let root = try makeM11TempDir(prefix: "m11-delete")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = OmpConfigurationStore(ompConfigRoot: root)
        #expect(throws: OmpConfigError.invalidCompactionThreshold("0%")) {
            try store.saveModelOverrides([
                OmpModelOverride(providerKey: "anthropic", modelID: "claude-sonnet-4-5", compactionThreshold: "0%"),
            ])
        }

        var agent = OmpConfigurationStore.builtInAgentTemplates[2] // code-reviewer
        agent.softRequestBudget = 50
        agent.isDisabled = true
        try store.saveAgent(agent)
        try store.saveSkill(OmpConfigurationStore.starterSkillTemplates[1])
        try store.savePrompt(OmpConfigurationStore.starterPromptTemplates[1])

        try store.deleteAgent(slug: "code-reviewer")
        try store.deleteSkill(slug: "typescript-strict-tests")
        try store.deletePrompt(slug: "fix-tests")

        let snap = try store.loadSnapshot()
        #expect(snap.agents.isEmpty)
        #expect(snap.skills.isEmpty)
        #expect(snap.prompts.isEmpty)
        let raw = try store.loadRawConfigFiles()["config.yml"] ?? ""
        #expect(!raw.contains("code-reviewer"))
    }

    @Test("Scrubs inline flow maps, quoted-comma headers, sequence items, and profile JSON secrets; rejects malformed profile JSON")
    func flowMapSequenceAndProfileJSONScrubbing() throws {
        let root = try makeM11TempDir(prefix: "m11-scrub-flow")
        defer { try? FileManager.default.removeItem(at: root) }

        let yaml = """
        anthropic: { apiKey: "custom-secret-xyz", maxTokens: 4096 }
        auth: { broker: { token: "raw" } }
        headers: { Accept: "a, b", Authorization: "Bearer xyz123456" }
        items:
          - apiKey: raw-secret-1
            model: claude-sonnet-4-5
          - headers: { Authorization: secret-hdr, X-Keep: "1, 2" }
          - apiKey: standalone-secret
        """
        let (sanitized, count) = OmpProfileArchiveService.scrubSecrets(inYAML: yaml)
        #expect(count == 6)
        #expect(!sanitized.contains("custom-secret-xyz"))
        #expect(!sanitized.contains("\"raw\""))
        #expect(!sanitized.contains("Bearer xyz123456"))
        #expect(!sanitized.contains("raw-secret-1"))
        #expect(!sanitized.contains("secret-hdr"))
        #expect(!sanitized.contains("standalone-secret"))
        #expect(sanitized.contains("maxTokens: 4096"))
        #expect(sanitized.contains("Accept: \"a, b\""))
        #expect(sanitized.contains("X-Keep: \"1, 2\""))
        #expect(sanitized.contains("model: claude-sonnet-4-5"))

        let reparsed = try OmpYAMLCodec.parse(sanitized)
        #expect(reparsed.value(forKey: "anthropic")?.value(forKey: "maxTokens")?.intValue == 4096)
        #expect(reparsed.value(forKey: "headers")?.value(forKey: "Accept")?.stringValue == "a, b")

        // Profile JSON scrubbing + malformed JSON rejection
        let service = OmpProfileArchiveService()
        let dirtyProfileJSON = """
        {
          "statuslinePreset": "minimal",
          "apiKey": "raw-top-level-key",
          "approvalRules": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "scope": "tool",
              "pattern": "sk-1234567890abcdef",
              "action": "deny",
              "enabled": true,
              "note": "Bearer secret-token-999"
            }
          ]
        }
        """
        let dirtyArchiveURL = root.appendingPathComponent("dirty-profile.zip")
        try buildM11TestZIP([
            M11ZipSpec(path: "vibearbor-profile.json", content: Data(dirtyProfileJSON.utf8)),
        ]).write(to: dirtyArchiveURL)

        let store = OmpConfigurationStore(ompConfigRoot: root.appendingPathComponent("omp"))
        let preview = try service.importProfileArchive(archiveURL: dirtyArchiveURL, into: store)
        #expect(preview.scrubbedSecretsCount == 3)
        let loadedRules = try store.loadApprovalRules()
        #expect(loadedRules.count == 1)
        #expect(loadedRules[0].pattern == "[REDACTED]")
        #expect(loadedRules[0].note == "Bearer [REDACTED]")

        let malformedURL = root.appendingPathComponent("malformed-profile.zip")
        try buildM11TestZIP([
            M11ZipSpec(path: "vibearbor-profile.json", content: Data("{not valid json".utf8)),
        ]).write(to: malformedURL)
        #expect(throws: OmpProfileArchiveError.invalidArchiveFormat("vibearbor-profile.json is invalid.")) {
            _ = try service.previewProfileArchive(archiveURL: malformedURL)
        }
    }

    @Test("ACPPermissionPolicy catches unspaced chained shell commands and whitespace-collapsed commandPrefix rules")
    func unspacedChainedCommandsAndWhitespaceCollapse() throws {
        let root = try makeM11TempDir(prefix: "m11-unspaced")
        defer { try? FileManager.default.removeItem(at: root) }

        let worktree = root.appendingPathComponent("wt", isDirectory: true)
        let dbDir = root.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)

        let policy = ACPPermissionPolicy(protectedDBURL: dbDir)

        for envCmd in ["cat .env&&echo ok", "echo ok;cat .env", "cat<.env"] {
            if case .requireUserConfirmation = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: envCmd),
                worktreeRoot: worktree.path
            ).decision { } else {
                Issue.record("Expected confirmation prompt for '\(envCmd)'")
            }
        }

        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .runShell, commandLine: "echo ok;/outside/file"),
            worktreeRoot: worktree.path
        ).decision { } else {
            Issue.record("Expected deny for unspaced outside path 'echo ok;/outside/file'")
        }

        policy.setCustomRules([
            OmpApprovalRule(scope: .commandPrefix, pattern: "git push", action: .deny),
        ])
        if case .deny = policy.evaluate(
            ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git  push origin main"),
            worktreeRoot: worktree.path
        ).decision { } else {
            Issue.record("Expected collapsed whitespace 'git  push' to match deny rule 'git push'")
        }
    }

    @Test("ZIP LFH vs CD mismatches, LFH encrypted flag, Deflate size mismatch, and empty-allowlist archive are rejected")
    func zipHeaderConsistencyAndEmptyProfileRejection() throws {
        let root = try makeM11TempDir(prefix: "m11-zip-lfh")
        defer { try? FileManager.default.removeItem(at: root) }

        let service = OmpProfileArchiveService()

        // 1. LFH vs CD filename mismatch
        var nameMismatchData = try buildM11TestZIP([
            M11ZipSpec(path: "config.yml", content: Data("x: 1".utf8)),
        ])
        // Overwrite 1st char of LFH filename ('c' -> 'd') at offset 30
        nameMismatchData[30] = UInt8(ascii: "d")
        let nameMismatchURL = root.appendingPathComponent("lfh-name-mismatch.zip")
        try nameMismatchData.write(to: nameMismatchURL)
        #expect(throws: OmpProfileArchiveError.invalidArchiveFormat("Local/Central filename mismatch for 'config.yml'.")) {
            _ = try service.previewProfileArchive(archiveURL: nameMismatchURL)
        }

        // 2. LFH encrypted bit set while CD flag is clear
        var lfhEncryptedData = try buildM11TestZIP([
            M11ZipSpec(path: "config.yml", content: Data("x: 1".utf8)),
        ])
        lfhEncryptedData[6] |= 0x01
        let lfhEncryptedURL = root.appendingPathComponent("lfh-encrypted.zip")
        try lfhEncryptedData.write(to: lfhEncryptedURL)
        #expect(throws: OmpProfileArchiveError.encryptedEntryRejected("config.yml")) {
            _ = try service.previewProfileArchive(archiveURL: lfhEncryptedURL)
        }

        // 3. Deflate uncompressed size mismatch (with matching CRC so size check is exercised)
        let payload = Data("modelRoles:\n  default: test/model\n".utf8)
        let deflateMismatchURL = root.appendingPathComponent("deflate-size-mismatch.zip")
        try buildM11TestZIP([
            M11ZipSpec(
                path: "config.yml",
                content: payload,
                method: 8,
                overrideUncompressedSize: UInt32(payload.count + 5)
            ),
        ]).write(to: deflateMismatchURL)
        #expect(throws: OmpProfileArchiveError.invalidArchiveFormat("Deflate uncompressed size mismatch for 'config.yml'.")) {
            _ = try service.previewProfileArchive(archiveURL: deflateMismatchURL)
        }

        // 4. Empty / disallowed-only archive must not wipe existing profile
        let store = OmpConfigurationStore(ompConfigRoot: root.appendingPathComponent("omp-existing"))
        try store.saveModelRolesAndFilters(
            modelRoles: [OmpModelRoleAssignment(role: "default", modelSpec: "anthropic/claude-sonnet-4-5")],
            enabledModels: [],
            modelProviderOrder: []
        )
        let disallowedOnlyURL = root.appendingPathComponent("disallowed-only.zip")
        try buildM11TestZIP([
            M11ZipSpec(path: ".DS_Store", content: Data("junk".utf8)),
            M11ZipSpec(path: "sessions/s1.jsonl", content: Data("{}".utf8)),
        ]).write(to: disallowedOnlyURL)
        #expect(throws: OmpProfileArchiveError.invalidArchiveFormat("Profile archive contains no supported configuration files.")) {
            _ = try service.importProfileArchive(archiveURL: disallowedOnlyURL, into: store)
        }
        let preserved = try store.loadSnapshot()
        #expect(preserved.modelRoles.first?.modelSpec == "anthropic/claude-sonnet-4-5")
    }

    @Test("YAML block scalars preserve # headings, blank lines, relative indent; duplicate top-level keys deduped; \\u001B escapes round-trip")
    func yamlBlockScalarDupesAndControlEscapes() throws {
        let root = try makeM11TempDir(prefix: "m11-yaml-adv")
        defer { try? FileManager.default.removeItem(at: root) }

        let yamlWithBlock = """
        notes: |
          # Heading

            indented line
          # Trailing hash
        after: ok
        """
        let parsedBlock = try OmpYAMLCodec.parse(yamlWithBlock)
        #expect(parsedBlock.value(forKey: "notes")?.stringValue == "# Heading\n\n  indented line\n# Trailing hash")
        #expect(parsedBlock.value(forKey: "after")?.stringValue == "ok")

        // \u001B control escape round-trip
        let escNode = OmpYAMLNode.mapping([("ansi", .string("a\u{001B}[31mred"))])
        let serializedEsc = OmpYAMLCodec.serialize(escNode)
        #expect(serializedEsc.contains("\\u001B"))
        #expect(try OmpYAMLCodec.parse(serializedEsc) == escNode)

        // Duplicate top-level key removal on save
        let store = OmpConfigurationStore(ompConfigRoot: root)
        let agentDir = try store.ensureAgentDirectory()
        let dupConfig = """
        symbolPreset: ascii
        mcp:
          keep: true
        symbolPreset: unicode
        """
        try Data(dupConfig.utf8).write(to: agentDir.appendingPathComponent("config.yml"), options: .atomic)
        try store.saveAppearance(OmpTUIAppearanceConfig(symbolPreset: .nerd))
        let updatedRaw = try store.loadRawConfigFiles()["config.yml"] ?? ""
        #expect(updatedRaw.components(separatedBy: "symbolPreset:").count - 1 == 1)
        #expect(updatedRaw.contains("symbolPreset: nerd"))
        #expect(updatedRaw.contains("mcp:"))

        // WorkspaceAgentsDocStore rejects relative worktreeRoot and '..'
        let docStore = WorkspaceAgentsDocStore(protectedDBURL: root.appendingPathComponent("db"))
        #expect(throws: OmpConfigError.self) {
            _ = try docStore.loadDocument(kind: .agentsMD, worktreeRoot: "relative/path")
        }
        #expect(throws: OmpConfigError.self) {
            _ = try docStore.loadDocument(kind: .agentsMD, worktreeRoot: "/tmp/../etc")
        }
        #expect(EntitlementProductSummary.annualSavingsPercent(monthlyPrice: .nan, yearlyPrice: 10) == nil)
    }

    @Test("ProviderModelCatalogService Ollama /api/show propagates CancellationError and redirectBlocked")
    func ollamaShowPropagatesCancellationAndRedirect() async throws {
        let root = try makeM11TempDir(prefix: "m11-ollama-sec")
        defer { try? FileManager.default.removeItem(at: root) }

        let tagsData = try JSONSerialization.data(withJSONObject: ["models": [["name": "llama3:8b"]]])
        let provider = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Local Ollama",
            baseURL: "http://mac-studio.local:11434/v1",
            isLANEndpoint: true,
            keychainTag: "test.ollama.sec",
            allowPlaintextLAN: true
        )

        // 1. 3xx redirect on /api/show must propagate redirectBlocked
        let redirectTransport = M11MockTransport { request in
            let url = request.url!
            if url.path.hasSuffix("/v1/models") {
                return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }
            if url.path == "/api/tags" {
                return (tagsData, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }
            return (
                Data(),
                HTTPURLResponse(
                    url: url,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "https://evil.example/steal"]
                )!
            )
        }
        let redirectService = ProviderModelCatalogService(
            transport: redirectTransport,
            cacheFileURL: root.appendingPathComponent("catalog-redirect.json")
        )
        await #expect(throws: ProviderModelCatalogService.CatalogError.redirectBlocked(statusCode: 302)) {
            _ = try await redirectService.fetchModels(for: provider, apiKey: "secret")
        }

        // 2. CancellationError on /api/show must propagate
        let cancelTransport = M11MockTransport { request in
            let url = request.url!
            if url.path.hasSuffix("/v1/models") {
                return (Data("{}".utf8), HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }
            if url.path == "/api/tags" {
                return (tagsData, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }
            throw CancellationError()
        }
        let cancelService = ProviderModelCatalogService(
            transport: cancelTransport,
            cacheFileURL: root.appendingPathComponent("catalog-cancel.json")
        )
        await #expect(throws: CancellationError.self) {
            _ = try await cancelService.fetchModels(for: provider, apiKey: nil)
        }
    }

    @Test("OmpComposerShape round-trips config.yml preserving sibling keys, syncs payload, and decodes legacy JSON")
    func composerShapePersistenceAndLegacyDecoding() throws {
        let root = try makeM11TempDir(prefix: "m11-composer-shape")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = OmpConfigurationStore(ompConfigRoot: root)
        let agentDir = try store.ensureAgentDirectory()
        let initialConfig = """
        composer:
          tokenRate: true
        symbolPreset: nerd
        """
        try Data(initialConfig.utf8).write(to: agentDir.appendingPathComponent("config.yml"), options: .atomic)

        var appearance = try store.loadSnapshot().appearance
        #expect(appearance.composerShape == .band)

        appearance.composerShape = .claude
        try store.saveAppearance(appearance)

        let rawYAML = try store.loadRawConfigFiles()["config.yml"] ?? ""
        #expect(rawYAML.contains("shape: claude"))
        #expect(rawYAML.contains("tokenRate: true"))

        let reloaded = try store.loadSnapshot()
        #expect(reloaded.appearance.composerShape == .claude)

        let payload = store.buildJSConfigSyncPayload()
        #expect(payload["composerShape"] as? String == "claude")

        let legacyJSON = Data(
            """
            {
              "statuslinePreset": "minimal",
              "darkTheme": "titanium",
              "lightTheme": "light",
              "symbolPreset": "nerd",
              "hideThinkingBlock": false
            }
            """.utf8
        )
        let decodedLegacy = try JSONDecoder().decode(OmpTUIAppearanceConfig.self, from: legacyJSON)
        #expect(decodedLegacy.composerShape == .band)
    }

    @Test("OmpVFSBridge notifies onOmpConfigMutated for agent/config.yml without triggering onFilesMutated")
    func vfsBridgeNotifiesOmpConfigMutationsSeparately() async throws {
        let root = try makeM11TempDir(prefix: "m11-vfs-omp-cfg")
        defer { try? FileManager.default.removeItem(at: root) }
        let ompRoot = root.appendingPathComponent("omp", isDirectory: true)
        let worktreeRoot = root.appendingPathComponent("worktree", isDirectory: true)
        let dbRoot = root.appendingPathComponent("db", isDirectory: true)
        try FileManager.default.createDirectory(at: ompRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktreeRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dbRoot, withIntermediateDirectories: true)

        final class PathCapture: @unchecked Sendable {
            private let lock = NSLock()
            var workspacePaths: [String] = []
            var ompConfigPaths: [String] = []
            func appendWorkspace(_ paths: [String]) { lock.withLock { workspacePaths.append(contentsOf: paths) } }
            func appendOmp(_ paths: [String]) { lock.withLock { ompConfigPaths.append(contentsOf: paths) } }
            func snapshot() -> ([String], [String]) { lock.withLock { (workspacePaths, ompConfigPaths) } }
        }
        let capture = PathCapture()
        let bridge = OmpVfsBridge(
            ompConfigRoot: ompRoot,
            allowedWorktreeRoots: [worktreeRoot],
            protectedDBURL: dbRoot,
            onFilesMutated: { paths in capture.appendWorkspace(paths) }
        )
        bridge.onOmpConfigMutated = { paths in capture.appendOmp(paths) }

        let targetURL = ompRoot.appendingPathComponent("agent/config.yml", isDirectory: false)
        let reply = await bridge.handleAsyncOp(
            [
                "op": "write",
                "path": targetURL.path,
                "contentBase64": Data("composer:\n  shape: claude\n".utf8).base64EncodedString(),
            ],
            worktreeRoot: worktreeRoot.path,
            canMutateWorktree: true
        )
        #expect(reply["ok"] as? Bool == true)

        try await Task.sleep(nanoseconds: 350_000_000)
        let (wsPaths, ompPaths) = capture.snapshot()
        #expect(wsPaths.isEmpty)
        #expect(ompPaths.contains { URL(fileURLWithPath: $0).lastPathComponent == "config.yml" })
    }
}
