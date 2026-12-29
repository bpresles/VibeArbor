#if DEBUG && os(iOS)
import Foundation
import OSLog
import VibeArborContracts
import VibeArborCore

/// Context passed from `RootIDEView` into `M11SmokeRunner` for automated `--auto-m11-smoke` verification.
@MainActor
struct M11SmokeContext {
    let appGroupContainer: AppGroupContainer
    let entitlementGate: EntitlementGate
    let preferencesStore: AppPreferencesStore
    let ompConfigStore: OmpConfigurationStore
    let ompHost: OmpWebKitHost
    let getSelectedWorkspacePath: @MainActor () -> String
    let restoreProviders: @MainActor () async -> Void
    let restoreOmpConfig: @MainActor () async -> Void
    let setActiveSmokeStatus: @MainActor (String) -> Void
}

/// Automated end-to-end M11 Simulator smoke verification suite (`--auto-m11-smoke`).
enum M11SmokeRunner {
    private static let logger = Logger(subsystem: "app.vibearbor.ios", category: "m11-smoke")

    enum SmokeError: LocalizedError {
        case failed(String)

        var errorDescription: String? {
            if case let .failed(detail) = self {
                return detail
            }
            return nil
        }
    }

    @MainActor
    static func runIfRequested(context: M11SmokeContext) async {
        guard ProcessInfo.processInfo.arguments.contains("--auto-m11-smoke") else {
            return
        }

        logger.notice("Starting --auto-m11-smoke verification…")
        context.entitlementGate.setDebugOverrideStatus(.lifetimeUnlocked)
        defer {
            context.entitlementGate.setDebugOverrideStatus(nil)
        }

        do {
            let layout = try context.appGroupContainer.prepareDirectoryLayout()

            let ready = await context.ompHost.waitUntilReady(timeoutSeconds: 20)
            guard ready else {
                throw SmokeError.failed("OmpWebKitHost did not become ready within 20 seconds.")
            }

            // Avoid startup .onChange(of: ompHost.isReady) race.
            try? await Task.sleep(for: .milliseconds(400))

            // Check 1: config.yml + models.yml overrides + 1-model catalog -> effectiveOmpConfig()
            try await runCheck1RolesAndOverrides(context: context, internalRoot: layout.internalRoot)

            // Check 2: Custom agents (clone software-architect, budget/disabled, main/sub rejection)
            try runCheck2AgentsAndReservedNames(internalRoot: layout.internalRoot)

            // Check 3: Skill + Prompt + AGENTS.md (symlink-escape rejection) + reloadDiscovery -> skillCount >= 1
            try await runCheck3SkillsPromptsAndAgentsDoc(context: context, internalRoot: layout.internalRoot)

            // Check 4: OmpApprovalRule evaluation & inviolable boundary checks
            try runCheck4ApprovalRules(internalRoot: layout.internalRoot)

            // Check 5: Live statusline presets, hideThinkingBlock, and 0/0 unlimited cost caps
            try await runCheck5StatuslineAndCostGuardrails(context: context, internalRoot: layout.internalRoot)

            // Check 6: Secret-scrubbed .omp-profile.zip export & isolated import
            try runCheck6ProfileArchiveExportImport(internalRoot: layout.internalRoot)

            await restoreRuntimeState(context: context)
            context.setActiveSmokeStatus("M11_SMOKE_ALL_PASS")
            logger.notice("M11_SMOKE_ALL_PASS (6/6 checks)")
        } catch {
            await restoreRuntimeState(context: context)
            let message = "M11_SMOKE_FAIL: \(error.localizedDescription)"
            context.setActiveSmokeStatus(message)
            logger.error("\(message, privacy: .public)")
        }
    }

    @MainActor
    private static func restoreRuntimeState(context: M11SmokeContext) async {
        await context.restoreProviders()
        await context.restoreOmpConfig()
    }

    // MARK: - Check 1: Model Roles, Enabled Models, Provider Order & models.yml Overrides

    @MainActor
    private static func runCheck1RolesAndOverrides(
        context: M11SmokeContext,
        internalRoot: URL
    ) async throws {
        let tempRoot = internalRoot.appendingPathComponent("m11-smoke-check1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = OmpConfigurationStore(ompConfigRoot: tempRoot)
        try store.saveModelRolesAndFilters(
            modelRoles: [
                OmpModelRoleAssignment(
                    role: "default",
                    modelSpec: "anthropic/claude-sonnet-4-5",
                    thinkingLevel: .high
                ),
                OmpModelRoleAssignment(
                    role: "architect",
                    modelSpec: "anthropic/claude-sonnet-4-5",
                    thinkingLevel: .xhigh
                ),
            ],
            enabledModels: ["anthropic/claude-sonnet-4-5"],
            modelProviderOrder: ["anthropic"]
        )
        try store.saveModelOverrides([
            OmpModelOverride(
                providerKey: "anthropic",
                modelID: "claude-sonnet-4-5",
                contextWindow: 1_048_576,
                maxTokens: 65_536,
                reasoning: true,
                inputCostPerMillion: 3.0,
                outputCostPerMillion: 15.0,
                compactionThreshold: "80%"
            ),
        ])

        let providerID = "m11-smoke-anthropic-\(UUID().uuidString)"
        let descriptor: [String: Any] = [
            "id": providerID,
            "kind": "anthropic",
            "displayName": "M11 Smoke Anthropic",
            "baseURL": "https://api.anthropic.com/v1",
            "defaultModel": "claude-sonnet-4-5",
            "isLANEndpoint": false,
            "hasKey": true,
            "models": ["claude-sonnet-4-5"],
            "modelCatalog": [
                [
                    "id": "claude-sonnet-4-5",
                    "name": "Claude Sonnet 4.5",
                    "contextWindow": 200_000,
                ],
            ],
        ]

        await context.ompHost.syncProviders(
            [descriptor],
            selectedProviderID: providerID,
            selectedModelID: "claude-sonnet-4-5"
        )
        let payload = store.buildJSConfigSyncPayload(appPreferences: nil, reloadDiscovery: false)
        await context.ompHost.syncOmpConfiguration(payload, reloadDiscovery: false)

        guard let effective = await context.ompHost.effectiveOmpConfig() else {
            throw SmokeError.failed("Check 1 failed: effectiveOmpConfig() returned nil")
        }

        let contextWindow = (effective["selectedModelContextWindow"] as? NSNumber)?.intValue
        guard contextWindow == 1_048_576 else {
            throw SmokeError.failed(
                "Check 1 failed: expected selectedModelContextWindow == 1048576, got \(String(describing: effective["selectedModelContextWindow"]))"
            )
        }

        let roles = effective["modelRoles"] as? [String: String] ?? [:]
        guard roles["default"] == "anthropic/claude-sonnet-4-5:high",
              roles["architect"] == "anthropic/claude-sonnet-4-5:xhigh"
        else {
            throw SmokeError.failed("Check 1 failed: unexpected modelRoles \(roles)")
        }

        let thresholds = effective["compactionModelThresholds"] as? [String: String] ?? [:]
        guard thresholds["anthropic/claude-sonnet-4-5"] == "80%" else {
            throw SmokeError.failed("Check 1 failed: unexpected compactionModelThresholds \(thresholds)")
        }

        let enabledModels = effective["enabledModels"] as? [String] ?? []
        let providerOrder = effective["modelProviderOrder"] as? [String] ?? []
        guard enabledModels == ["anthropic/claude-sonnet-4-5"],
              providerOrder == ["anthropic"]
        else {
            throw SmokeError.failed("Check 1 failed: enabledModels=\(enabledModels), providerOrder=\(providerOrder)")
        }

        logger.notice("Check 1/6 OK: config.yml + models.yml overrides + 1-model catalog verified via effectiveOmpConfig()")
    }

    // MARK: - Check 2: Custom Agents & Reserved Names

    private static func runCheck2AgentsAndReservedNames(internalRoot: URL) throws {
        let tempRoot = internalRoot.appendingPathComponent("m11-smoke-check2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = OmpConfigurationStore(ompConfigRoot: tempRoot)
        guard var architect = OmpConfigurationStore.builtInAgentTemplates.first(where: { $0.slug == "software-architect" }) else {
            throw SmokeError.failed("Check 2 failed: builtInAgentTemplates missing software-architect")
        }
        architect.softRequestBudget = 18
        architect.isDisabled = true
        try store.saveAgent(architect)

        let reloaded = try store.loadSnapshot()
        guard let loadedAgent = reloaded.agents.first(where: { $0.slug == "software-architect" }),
              loadedAgent.softRequestBudget == 18,
              loadedAgent.isDisabled == true
        else {
            throw SmokeError.failed("Check 2 failed: reloaded agent missing budget/disabled state")
        }

        for reserved in ["main", "sub", "MAIN", "Sub"] {
            do {
                try store.saveAgent(
                    OmpCustomAgentSpec(
                        slug: reserved,
                        name: reserved,
                        description: "Reserved name should fail"
                    )
                )
                throw SmokeError.failed("Check 2 failed: reserved agent name '\(reserved)' was unexpectedly accepted")
            } catch OmpConfigError.reservedAgentName {
                // Expected
            }
        }

        logger.notice("Check 2/6 OK: software-architect clone, task budget/disabled sync, and main/sub rejection verified")
    }

    // MARK: - Check 3: Skills, Prompts, AGENTS.md & Live Discovery Reload

    @MainActor
    private static func runCheck3SkillsPromptsAndAgentsDoc(
        context: M11SmokeContext,
        internalRoot: URL
    ) async throws {
        let tempWorktree = internalRoot.appendingPathComponent("m11-smoke-worktree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWorktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempWorktree) }

        let docStore = WorkspaceAgentsDocStore(appGroupContainer: context.appGroupContainer)
        let sampleAgentsMD = "# AGENTS.md\n- Use strict TypeScript.\n"
        try docStore.saveDocument(kind: .agentsMD, content: sampleAgentsMD, worktreeRoot: tempWorktree.path)
        let readBack = try docStore.loadDocument(kind: .agentsMD, worktreeRoot: tempWorktree.path)
        guard readBack == sampleAgentsMD else {
            throw SmokeError.failed("Check 3 failed: AGENTS.md round-trip mismatch")
        }

        // Verify symlink-escape rejection for CLAUDE.md
        let outsideFile = internalRoot.appendingPathComponent("m11-outside-\(UUID().uuidString).md", isDirectory: false)
        try Data("outside".utf8).write(to: outsideFile)
        defer { try? FileManager.default.removeItem(at: outsideFile) }
        let symlinkTarget = tempWorktree.appendingPathComponent("CLAUDE.md", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkTarget, withDestinationURL: outsideFile)

        do {
            try docStore.saveDocument(kind: .claudeMD, content: "malicious", worktreeRoot: tempWorktree.path)
            throw SmokeError.failed("Check 3 failed: symlink escape in CLAUDE.md was unexpectedly accepted")
        } catch OmpConfigError.symlinkRejected {
            // Expected
        }

        let skillSlug = "m11-smoke-skill-\(UUID().uuidString.prefix(8).lowercased())"
        let promptSlug = "m11-review-\(UUID().uuidString.prefix(8).lowercased())"
        let skillsDir = context.ompConfigStore.agentDirectory.appendingPathComponent("skills", isDirectory: true)
        let promptsDir = context.ompConfigStore.agentDirectory.appendingPathComponent("prompts", isDirectory: true)
        let skillsDirExistedBefore = FileManager.default.fileExists(atPath: skillsDir.path)
        let promptsDirExistedBefore = FileManager.default.fileExists(atPath: promptsDir.path)
        defer {
            try? context.ompConfigStore.deleteSkill(slug: skillSlug)
            try? context.ompConfigStore.deletePrompt(slug: promptSlug)
            if !skillsDirExistedBefore,
               let remaining = try? FileManager.default.contentsOfDirectory(atPath: skillsDir.path),
               remaining.isEmpty
            {
                try? FileManager.default.removeItem(at: skillsDir)
            }
            if !promptsDirExistedBefore,
               let remaining = try? FileManager.default.contentsOfDirectory(atPath: promptsDir.path),
               remaining.isEmpty
            {
                try? FileManager.default.removeItem(at: promptsDir)
            }
        }

        try context.ompConfigStore.saveSkill(
            OmpSkillDocument(
                slug: skillSlug,
                name: "M11 Smoke Skill",
                description: "Verify live skill discovery reload on iPadOS runtime",
                enabled: true,
                body: "# M11 Smoke Skill\nAlways run unit tests."
            )
        )
        try context.ompConfigStore.savePrompt(
            OmpPromptTemplateDocument(
                slug: promptSlug,
                description: "M11 Smoke Prompt",
                body: "Inspect $ARGUMENTS carefully."
            )
        )

        let rawWorktree = context.getSelectedWorkspacePath()
        let activeRoot = rawWorktree.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? tempWorktree.path
            : rawWorktree
        await context.ompHost.rehydrateWorkspace(worktreeRoot: activeRoot)
        let payload = context.ompConfigStore.buildJSConfigSyncPayload(appPreferences: nil, reloadDiscovery: true)
        await context.ompHost.syncOmpConfiguration(payload, reloadDiscovery: true)

        var observedSkillCount = 0
        for _ in 0..<15 {
            if let eff = await context.ompHost.effectiveOmpConfig(),
               let count = (eff["skillCount"] as? NSNumber)?.intValue,
               count >= 1
            {
                observedSkillCount = count
                break
            }
            try? await Task.sleep(for: .milliseconds(120))
        }

        guard observedSkillCount >= 1 else {
            throw SmokeError.failed("Check 3 failed: expected skillCount >= 1 after reloadDiscovery=true, got \(observedSkillCount)")
        }

        logger.notice("Check 3/6 OK: Skill, Prompt, AGENTS.md, symlink-escape rejection, and skillCount=\(observedSkillCount) verified")
    }

    // MARK: - Check 4: Approval Rules & Inviolable Boundaries

    private static func runCheck4ApprovalRules(internalRoot: URL) throws {
        let tempDir = internalRoot.appendingPathComponent("m11-smoke-check4-\(UUID().uuidString)", isDirectory: true)
        let worktree = tempDir.appendingPathComponent("repo", isDirectory: true)
        let dbDir = tempDir.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let policy = ACPPermissionPolicy(protectedDBURL: dbDir)
        policy.setCustomRules([
            OmpApprovalRule(scope: .commandPrefix, pattern: "git push", action: .deny),
            OmpApprovalRule(scope: .domain, pattern: "docs.swift.org", action: .allow),
            OmpApprovalRule(scope: .tool, pattern: "readFile", action: .allow),
        ])

        let gitPushEval = policy.evaluate(
            ACPActionDescriptor(toolKind: .gitCommand, commandLine: "git push origin main"),
            worktreeRoot: worktree.path
        )
        guard case .deny = gitPushEval.decision else {
            throw SmokeError.failed("Check 4 failed: expected .deny for git push, got \(gitPushEval.decision)")
        }

        let docsEval = policy.evaluate(
            ACPActionDescriptor(toolKind: .webFetch, host: "docs.swift.org"),
            worktreeRoot: worktree.path
        )
        guard case .autoApprove = docsEval.decision else {
            throw SmokeError.failed("Check 4 failed: expected .autoApprove for docs.swift.org, got \(docsEval.decision)")
        }

        let dbTarget = dbDir.appendingPathComponent("secret.sqlite", isDirectory: false)
        let dbEval = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: dbTarget.path),
            worktreeRoot: worktree.path
        )
        guard case .deny = dbEval.decision else {
            throw SmokeError.failed("Check 4 failed: protectedDBURL must never be bypassed by .allow rule")
        }

        let envTarget = worktree.appendingPathComponent(".env", isDirectory: false)
        let envEval = policy.evaluate(
            ACPActionDescriptor(toolKind: .readFile, targetPath: envTarget.path),
            worktreeRoot: worktree.path
        )
        guard case .requireUserConfirmation = envEval.decision else {
            throw SmokeError.failed("Check 4 failed: .env must never be auto-approved by .allow rule")
        }

        logger.notice("Check 4/6 OK: OmpApprovalRule precedence and inviolable DB/.env guards verified")
    }

    // MARK: - Check 5: Live Statusline Presets, Hide Thinking & 0/0 Cost Caps

    @MainActor
    private static func runCheck5StatuslineAndCostGuardrails(
        context: M11SmokeContext,
        internalRoot: URL
    ) async throws {
        let tempRoot = internalRoot.appendingPathComponent("m11-smoke-check5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = OmpConfigurationStore(ompConfigRoot: tempRoot)

        let presetsToCheck: [(preset: OmpStatuslinePreset, expectedEnabled: Bool)] = [
            (.pastelOpenRouter, true),
            (.compactIPadSplit, true),
            (.minimal, true),
            (.hidden, false),
        ]

        for (preset, expectedEnabled) in presetsToCheck {
            let appearance = OmpTUIAppearanceConfig(
                statuslinePreset: preset,
                darkTheme: "titanium",
                lightTheme: "light",
                symbolPreset: .unicode,
                hideThinkingBlock: true,
                sessionWarnCostUSD: 0,
                sessionMaxCostUSD: 0,
                openRouterWeeklyLimitUSD: preset == .pastelOpenRouter ? 12.5 : nil,
                openRouterMonthlyLimitUSD: preset == .pastelOpenRouter ? 45.0 : nil
            )
            try store.saveAppearance(appearance)
            let payload = store.buildJSConfigSyncPayload(appPreferences: nil, reloadDiscovery: false)
            await context.ompHost.syncOmpConfiguration(payload, reloadDiscovery: false)

            guard let eff = await context.ompHost.effectiveOmpConfig() else {
                throw SmokeError.failed("Check 5 failed: effectiveOmpConfig() nil for preset \(preset.rawValue)")
            }

            let actualPreset = eff["statuslinePreset"] as? String
            let actualEnabled = (eff["statuslineEnabled"] as? NSNumber)?.boolValue
            let hideThinking = (eff["hideThinkingBlock"] as? NSNumber)?.boolValue
            let warnVal = eff["warnCost"]
            let maxVal = eff["maxCost"]
            let isWarnNull = (warnVal == nil || warnVal is NSNull)
            let isMaxNull = (maxVal == nil || maxVal is NSNull)

            guard actualPreset == preset.rawValue,
                  actualEnabled == expectedEnabled,
                  hideThinking == true,
                  isWarnNull,
                  isMaxNull
            else {
                throw SmokeError.failed(
                    "Check 5 failed for \(preset.rawValue): preset=\(String(describing: actualPreset)) enabled=\(String(describing: actualEnabled)) hideThinking=\(String(describing: hideThinking)) warnCost=\(String(describing: warnVal)) maxCost=\(String(describing: maxVal))"
                )
            }

            if preset == .pastelOpenRouter {
                let weekly = (eff["openRouterWeeklyLimitUSD"] as? NSNumber)?.doubleValue
                let monthly = (eff["openRouterMonthlyLimitUSD"] as? NSNumber)?.doubleValue
                guard weekly == 12.5, monthly == 45.0 else {
                    throw SmokeError.failed("Check 5 failed: OpenRouter limits mismatch weekly=\(String(describing: weekly)) monthly=\(String(describing: monthly))")
                }
            }
        }

        logger.notice("Check 5/6 OK: Statusline presets, hideThinkingBlock, and 0/0 unlimited cost caps verified")
    }

    // MARK: - Check 6: Profile ZIP Export Scrubbing & Isolated Import

    private static func runCheck6ProfileArchiveExportImport(internalRoot: URL) throws {
        let tempDir = internalRoot.appendingPathComponent("m11-smoke-check6-\(UUID().uuidString)", isDirectory: true)
        let exportRoot = tempDir.appendingPathComponent("export-profile", isDirectory: true)
        let importRoot = tempDir.appendingPathComponent("import-profile", isDirectory: true)
        try FileManager.default.createDirectory(at: exportRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: importRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let exportStore = OmpConfigurationStore(ompConfigRoot: exportRoot)
        try exportStore.saveAgent(
            OmpCustomAgentSpec(
                slug: "smoke-reviewer",
                name: "smoke-reviewer",
                description: "Review changes in smoke test",
                models: ["@slow"],
                systemPrompt: "Inspect carefully."
            )
        )
        try exportStore.saveSkill(
            OmpSkillDocument(
                slug: "smoke-skill",
                name: "Smoke Skill",
                description: "Skill for zip export smoke test",
                enabled: true,
                body: "# Skill"
            )
        )

        // Inject a secret key directly into config.yml to verify scrubbing.
        let configURL = exportStore.agentDirectory.appendingPathComponent("config.yml", isDirectory: false)
        let existingConfig = (try? String(contentsOf: configURL, encoding: .utf8)) ?? ""
        let fakeSecret = "sk-secret-smoke-123"
        let injectedConfig = existingConfig + "\napiKey: \(fakeSecret)\n"
        try Data(injectedConfig.utf8).write(to: configURL, options: .atomic)

        let archiveService = OmpProfileArchiveService()
        let (archiveURL, exportPreview) = try archiveService.exportProfileArchive(
            from: exportStore,
            outputDirectory: tempDir
        )
        defer { try? FileManager.default.removeItem(at: archiveURL) }

        guard exportPreview.scrubbedSecretsCount >= 1 else {
            throw SmokeError.failed("Check 6 failed: expected scrubbedSecretsCount >= 1, got \(exportPreview.scrubbedSecretsCount)")
        }

        let zipBytes = try Data(contentsOf: archiveURL)
        guard zipBytes.range(of: Data(fakeSecret.utf8)) == nil else {
            throw SmokeError.failed("Check 6 failed: secret bytes leaked into .omp-profile.zip")
        }

        let importStore = OmpConfigurationStore(ompConfigRoot: importRoot)
        let importPreview = try archiveService.importProfileArchive(archiveURL: archiveURL, into: importStore)
        guard importPreview.agentCount == 1, importPreview.skillCount == 1 else {
            throw SmokeError.failed("Check 6 failed: unexpected import preview counts \(importPreview)")
        }

        let importedFiles = try importStore.loadRawConfigFiles()
        for (path, content) in importedFiles {
            if content.contains(fakeSecret) {
                throw SmokeError.failed("Check 6 failed: secret found in imported file \(path)")
            }
        }
        let importedSnapshot = try importStore.loadSnapshot()
        guard importedSnapshot.agents.contains(where: { $0.slug == "smoke-reviewer" }),
              importedSnapshot.skills.contains(where: { $0.slug == "smoke-skill" })
        else {
            throw SmokeError.failed("Check 6 failed: imported snapshot missing expected agent or skill")
        }

        logger.notice("Check 6/6 OK: Secret-scrubbed .omp-profile.zip export & isolated import verified")
    }
}
#endif
