import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("M10.1 Settings, Preferences, KnownHosts, MCPStore, Reorder & Maintenance")
struct M10SettingsTests {

    // MARK: - Helpers

    private func makeTempDirectory(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeIsolatedUserDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "app.vibearbor.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    // MARK: - AppPreferencesStore

    @Test("AppPreferencesStore persists values, clamps bounds, strips control chars, and resets to defaults")
    @MainActor
    func appPreferencesStoreLifecycle() {
        let (defaults, suiteName) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppPreferencesStore(defaults: defaults)
        #expect(store.snapshot() == AppSettingsSnapshot())

        store.appearanceMode = .dark
        store.keepAwakeDuringAgentRuns = false
        store.terminalFont = .sfMono
        store.terminalFontSize = 42.0 // clamps to 24.0
        store.editorFontSize = 4.0 // clamps to 10.0
        store.defaultDevServerAllowLAN = true
        store.ompStatuslineEnabled = false
        store.ompShowThinkingBlocks = false
        store.ompSessionWarnCostUSD = -5.0 // clamps to 0.0
        store.ompSessionMaxCostUSD = 5000.0 // clamps to 1000.0
        store.gitUserName = "  Ada\0\r\n Lovelace  "
        store.gitUserEmail = "\n ada@example.com\0 "

        #expect(store.terminalFontSize == 24.0)
        #expect(store.editorFontSize == 10.0)
        #expect(store.ompSessionWarnCostUSD == 0.0)
        #expect(store.ompSessionMaxCostUSD == 1000.0)
        #expect(store.gitUserName == "Ada Lovelace")
        #expect(store.gitUserEmail == "ada@example.com")

        // Reload in a fresh store instance backed by the same UserDefaults suite
        let reloaded = AppPreferencesStore(defaults: defaults)
        #expect(reloaded.appearanceMode == .dark)
        #expect(reloaded.keepAwakeDuringAgentRuns == false)
        #expect(reloaded.terminalFont == .sfMono)
        #expect(reloaded.terminalFontSize == 24.0)
        #expect(reloaded.editorFontSize == 10.0)
        #expect(reloaded.defaultDevServerAllowLAN == true)
        #expect(reloaded.ompStatuslineEnabled == false)
        #expect(reloaded.ompShowThinkingBlocks == false)
        #expect(reloaded.ompSessionWarnCostUSD == 0.0)
        #expect(reloaded.ompSessionMaxCostUSD == 1000.0)
        #expect(reloaded.gitUserName == "Ada Lovelace")
        #expect(reloaded.gitUserEmail == "ada@example.com")

        // NaN values fall back cleanly to valid defaults; infinity clamps to bounds
        reloaded.terminalFontSize = .nan
        #expect(reloaded.terminalFontSize == 13.5)
        reloaded.terminalFontSize = .infinity
        #expect(reloaded.terminalFontSize == 24.0)
        reloaded.editorFontSize = -.infinity
        #expect(reloaded.editorFontSize == 10.0)

        // warnCost <= maxCost invariant when maxCost > 0, and independent when maxCost == 0 (unlimited)
        let clampedSnapshot = AppSettingsSnapshot(ompSessionWarnCostUSD: 80.0, ompSessionMaxCostUSD: 40.0)
        #expect(clampedSnapshot.ompSessionMaxCostUSD == 40.0)
        #expect(clampedSnapshot.ompSessionWarnCostUSD == 40.0)

        let unlimitedMaxSnapshot = AppSettingsSnapshot(ompSessionWarnCostUSD: 5.0, ompSessionMaxCostUSD: 0.0)
        #expect(unlimitedMaxSnapshot.ompSessionMaxCostUSD == 0.0)
        #expect(unlimitedMaxSnapshot.ompSessionWarnCostUSD == 5.0)

        reloaded.ompSessionMaxCostUSD = 50.0
        reloaded.ompSessionWarnCostUSD = 75.0
        #expect(reloaded.ompSessionWarnCostUSD == 50.0)
        reloaded.ompSessionMaxCostUSD = 20.0
        #expect(reloaded.ompSessionMaxCostUSD == 20.0)
        #expect(reloaded.ompSessionWarnCostUSD == 20.0)
        reloaded.ompSessionMaxCostUSD = 0.0
        reloaded.ompSessionWarnCostUSD = 5.0
        #expect(reloaded.ompSessionMaxCostUSD == 0.0)
        #expect(reloaded.ompSessionWarnCostUSD == 5.0)

        reloaded.ompSessionMaxCostUSD = .infinity
        #expect(reloaded.ompSessionMaxCostUSD == 1000.0)
        reloaded.ompSessionWarnCostUSD = -.infinity
        #expect(reloaded.ompSessionWarnCostUSD == 0.0)

        // Reset restores defaults and clears persisted overrides
        reloaded.resetToDefaults()
        #expect(reloaded.snapshot() == AppSettingsSnapshot())

        let afterReset = AppPreferencesStore(defaults: defaults)
        #expect(afterReset.snapshot() == AppSettingsSnapshot())
    }

    @Test("AppSettingsSnapshot and AppPreferencesStore default terminalOptionAsMetaKey to false, decode legacy JSON, persist, and reset")
    @MainActor
    func terminalOptionAsMetaKeyLifecycle() throws {
        let defaultsSnap = AppSettingsSnapshot()
        #expect(defaultsSnap.terminalOptionAsMetaKey == false)

        let legacyJSON = Data("""
        {
          "appearanceMode": "system",
          "keepAwakeDuringAgentRuns": true,
          "terminalFont": "hackNerdFont",
          "terminalFontSize": 13.5,
          "editorFontSize": 13.5,
          "defaultDevServerAllowLAN": false,
          "ompStatuslineEnabled": true,
          "ompShowThinkingBlocks": true,
          "ompSessionWarnCostUSD": 5.0,
          "ompSessionMaxCostUSD": 25.0,
          "gitUserName": "",
          "gitUserEmail": "",
          "editorFormatter": "auto",
          "editorFormatOnSave": false
        }
        """.utf8)
        let decodedLegacy = try JSONDecoder().decode(AppSettingsSnapshot.self, from: legacyJSON)
        #expect(decodedLegacy.terminalOptionAsMetaKey == false)

        let (defaults, suiteName) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppPreferencesStore(defaults: defaults)
        #expect(store.terminalOptionAsMetaKey == false)
        store.terminalOptionAsMetaKey = true
        #expect(store.snapshot().terminalOptionAsMetaKey == true)

        let reloaded = AppPreferencesStore(defaults: defaults)
        #expect(reloaded.terminalOptionAsMetaKey == true)

        reloaded.resetToDefaults()
        #expect(reloaded.terminalOptionAsMetaKey == false)
        #expect(AppPreferencesStore(defaults: defaults).terminalOptionAsMetaKey == false)
    }

    @Test("Editor font, inline AI, and cloud consent settings validate defaults, normalization, clamping, legacy JSON, persistence, and reset")
    @MainActor
    func editorFontAndCopilotSettingsLifecycle() throws {
        let defaultsSnap = AppSettingsSnapshot()
        #expect(defaultsSnap.editorFont == .sfMono)
        #expect(defaultsSnap.editorCopilotEnabled == false)
        #expect(defaultsSnap.editorCopilotModel == "")
        #expect(defaultsSnap.editorCopilotDebounceMs == 350)
        #expect(defaultsSnap.editorCopilotBlockSensitiveFiles == true)
        #expect(defaultsSnap.editorInlineAIProviderID == "")
        #expect(defaultsSnap.cloudAIDataConsentGranted == false)
        #expect(defaultsSnap.consentedCloudAIHosts == [])

        // EditorFontChoice metadata & CaseIterable order (.sfMono first)
        #expect(EditorFontChoice.allCases == [.sfMono, .hackNerdFont, .menlo])
        #expect(EditorFontChoice.sfMono.displayName == "SF Mono (System)")
        #expect(EditorFontChoice.sfMono.postScriptName == "SFMono-Regular")
        #expect(EditorFontChoice.hackNerdFont.displayName == "Hack Nerd Font Mono")
        #expect(EditorFontChoice.hackNerdFont.postScriptName == "HackNFM-Regular")
        #expect(EditorFontChoice.menlo.displayName == "Menlo")
        #expect(EditorFontChoice.menlo.postScriptName == "Menlo-Regular")

        // Legacy Copilot model IDs normalize to empty string ("")
        #expect(AppSettingsSnapshot.sanitizeCopilotModel("auto") == "")
        #expect(AppSettingsSnapshot.sanitizeCopilotModel("AUTO") == "")
        #expect(AppSettingsSnapshot.sanitizeCopilotModel("gpt-41-copilot") == "")
        #expect(AppSettingsSnapshot.sanitizeCopilotModel("GPT-4O-COPILOT") == "")

        // Clamping & model sanitization in AppSettingsSnapshot
        let providerUUID = UUID().uuidString
        let clampedSnapshot = AppSettingsSnapshot(
            editorFont: .hackNerdFont,
            editorCopilotEnabled: true,
            editorCopilotModel: "  gpt-4o-mini \n",
            editorCopilotDebounceMs: 50,
            editorCopilotBlockSensitiveFiles: false,
            editorInlineAIProviderID: "  \(providerUUID)\n ",
            cloudAIDataConsentGranted: true,
            consentedCloudAIHosts: ["  API.OpenAI.COM ", "api.openai.com", "api.anthropic.com"]
        )
        #expect(clampedSnapshot.editorFont == .hackNerdFont)
        #expect(clampedSnapshot.editorCopilotEnabled == true)
        #expect(clampedSnapshot.editorCopilotModel == "gpt-4o-mini")
        #expect(clampedSnapshot.editorCopilotDebounceMs == 150)
        #expect(clampedSnapshot.editorCopilotBlockSensitiveFiles == false)
        #expect(clampedSnapshot.editorInlineAIProviderID == providerUUID)
        #expect(clampedSnapshot.cloudAIDataConsentGranted == true)
        #expect(clampedSnapshot.consentedCloudAIHosts == ["api.anthropic.com", "api.openai.com"])

        let upperClamped = AppSettingsSnapshot(
            editorCopilotModel: "  \t\n ",
            editorCopilotDebounceMs: 5000
        )
        #expect(upperClamped.editorCopilotModel == "")
        #expect(upperClamped.editorCopilotDebounceMs == 1500)

        // Legacy JSON missing new keys or having legacy "auto" decodes cleanly with migrated defaults
        let legacyJSON = Data("""
        {
          "appearanceMode": "dark",
          "keepAwakeDuringAgentRuns": false,
          "terminalFont": "menlo",
          "terminalFontSize": 14.0,
          "editorFontSize": 15.0,
          "defaultDevServerAllowLAN": true,
          "ompStatuslineEnabled": true,
          "ompShowThinkingBlocks": false,
          "ompSessionWarnCostUSD": 4.0,
          "ompSessionMaxCostUSD": 20.0,
          "gitUserName": "Ada",
          "gitUserEmail": "ada@example.com",
          "editorFormatter": "biome",
          "editorFormatOnSave": true,
          "terminalOptionAsMetaKey": true,
          "editorCopilotModel": "gpt-41-copilot"
        }
        """.utf8)
        let decodedLegacy = try JSONDecoder().decode(AppSettingsSnapshot.self, from: legacyJSON)
        #expect(decodedLegacy.appearanceMode == .dark)
        #expect(decodedLegacy.editorFont == .sfMono)
        #expect(decodedLegacy.editorCopilotEnabled == false)
        #expect(decodedLegacy.editorCopilotModel == "")
        #expect(decodedLegacy.editorCopilotDebounceMs == 350)
        #expect(decodedLegacy.editorCopilotBlockSensitiveFiles == true)
        #expect(decodedLegacy.editorInlineAIProviderID == "")
        #expect(decodedLegacy.cloudAIDataConsentGranted == false)
        #expect(decodedLegacy.consentedCloudAIHosts == [])

        // Full Codable round-trip
        let encoded = try JSONEncoder().encode(clampedSnapshot)
        let roundtripped = try JSONDecoder().decode(AppSettingsSnapshot.self, from: encoded)
        #expect(roundtripped == clampedSnapshot)

        // AppPreferencesStore persistence, clamping, trimming, consent helpers, and reset
        let (defaults, suiteName) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppPreferencesStore(defaults: defaults)
        #expect(store.editorFont == .sfMono)
        #expect(store.editorCopilotEnabled == false)
        #expect(store.editorCopilotModel == "")
        #expect(store.editorCopilotDebounceMs == 350)
        #expect(store.editorCopilotBlockSensitiveFiles == true)
        #expect(store.editorInlineAIProviderID == "")
        #expect(store.cloudAIDataConsentGranted == false)
        #expect(store.consentedCloudAIHosts == [])

        // Host normalization & cloud vs LAN consent checks
        #expect(AppPreferencesStore.normalizedConsentHost(from: "https://Api.OpenAI.com/v1") == "api.openai.com")
        #expect(AppPreferencesStore.normalizedConsentHost(from: "openrouter.ai") == "openrouter.ai")
        #expect(AppPreferencesStore.normalizedConsentHost(from: "  ") == nil)

        let cloudOpenAI = LLMProviderConfig(
            kind: .openAI,
            displayName: "OpenAI",
            baseURL: "https://api.openai.com/v1",
            defaultModel: "gpt-4o-mini",
            isLANEndpoint: false,
            keychainTag: "app.vibearbor.llm.oai"
        )
        let cloudAnthropic = LLMProviderConfig(
            kind: .anthropic,
            displayName: "Anthropic",
            baseURL: "https://api.anthropic.com/v1",
            defaultModel: "claude-sonnet-4-5",
            isLANEndpoint: false,
            keychainTag: "app.vibearbor.llm.ant"
        )
        let lanOllama = LLMProviderConfig(
            kind: .customOpenAILAN,
            displayName: "Ollama",
            baseURL: "http://192.168.1.50:11434/v1",
            defaultModel: "qwen2.5-coder:7b",
            isLANEndpoint: true,
            keychainTag: "app.vibearbor.llm.ollama",
            allowPlaintextLAN: true
        )

        #expect(!store.hasCloudAIConsent(forProvider: cloudOpenAI))
        #expect(store.hasCloudAIConsent(forProvider: lanOllama))

        store.grantCloudAIConsent(forHost: "https://Api.OpenAI.com/v1")
        #expect(store.cloudAIDataConsentGranted == true)
        #expect(store.consentedCloudAIHosts == ["api.openai.com"])
        #expect(store.hasCloudAIConsent(forHost: "api.openai.com"))
        #expect(store.hasCloudAIConsent(forProvider: cloudOpenAI))
        #expect(!store.hasCloudAIConsent(forProvider: cloudAnthropic))

        store.revokeAllCloudAIConsent()
        #expect(store.cloudAIDataConsentGranted == false)
        #expect(store.consentedCloudAIHosts == [])
        #expect(!store.hasCloudAIConsent(forProvider: cloudOpenAI))

        store.grantCloudAIConsent(forHost: "api.openai.com")
        store.editorFont = .menlo
        store.editorCopilotEnabled = true
        store.editorCopilotModel = "  claude-3.5-sonnet  "
        store.editorCopilotDebounceMs = 42
        store.editorCopilotBlockSensitiveFiles = false
        store.editorInlineAIProviderID = "  \(providerUUID)  "
        #expect(store.editorCopilotModel == "claude-3.5-sonnet")
        #expect(store.editorCopilotDebounceMs == 150)
        #expect(store.editorInlineAIProviderID == providerUUID)

        store.editorCopilotDebounceMs = 2400
        #expect(store.editorCopilotDebounceMs == 1500)

        store.editorCopilotModel = "gpt-4o-copilot"
        #expect(store.editorCopilotModel == "")

        store.editorCopilotModel = "gpt-4o"
        store.editorCopilotDebounceMs = 600

        let reloaded = AppPreferencesStore(defaults: defaults)
        #expect(reloaded.editorFont == .menlo)
        #expect(reloaded.editorCopilotEnabled == true)
        #expect(reloaded.editorCopilotModel == "gpt-4o")
        #expect(reloaded.editorCopilotDebounceMs == 600)
        #expect(reloaded.editorCopilotBlockSensitiveFiles == false)
        #expect(reloaded.editorInlineAIProviderID == providerUUID)
        #expect(reloaded.cloudAIDataConsentGranted == true)
        #expect(reloaded.consentedCloudAIHosts == ["api.openai.com"])

        reloaded.resetToDefaults()
        #expect(reloaded.editorFont == .sfMono)
        #expect(reloaded.editorCopilotEnabled == false)
        #expect(reloaded.editorCopilotModel == "")
        #expect(reloaded.editorCopilotDebounceMs == 350)
        #expect(reloaded.editorCopilotBlockSensitiveFiles == true)
        #expect(reloaded.editorInlineAIProviderID == "")
        #expect(reloaded.cloudAIDataConsentGranted == false)
        #expect(reloaded.consentedCloudAIHosts == [])

        let afterReset = AppPreferencesStore(defaults: defaults)
        #expect(afterReset.snapshot() == AppSettingsSnapshot())
    }

    // MARK: - GitIdentityInjector

    @Test("GitIdentityInjector injects only for commit/rebase/pull/tag commands and respects argv and repo/worktree config")
    func gitIdentityInjectorBehavior() throws {
        let root = try makeTempDirectory(prefix: "git-id")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Non-commit subcommands are never modified
        #expect(
            GitIdentityInjector.injectIfNeeded(
                argv: ["status", "--short"],
                repoPath: nil,
                userName: "Ada",
                userEmail: "ada@example.com"
            ) == ["status", "--short"]
        )
        #expect(
            GitIdentityInjector.injectIfNeeded(
                argv: ["log", "-n", "5"],
                repoPath: nil,
                userName: "Ada",
                userEmail: "ada@example.com"
            ) == ["log", "-n", "5"]
        )

        // 2. Commit/tag/merge/rebase/pull subcommands receive sanitized identity when unconfigured
        for subcommand in ["commit", "merge", "cherry-pick", "revert", "rebase", "pull", "tag"] {
            let injected = GitIdentityInjector.injectIfNeeded(
                argv: [subcommand, "-m", "msg"],
                repoPath: nil,
                userName: "Ada\n",
                userEmail: "ada@example.com\0"
            )
            #expect(injected == ["-c", "user.name=Ada", "-c", "user.email=ada@example.com", subcommand, "-m", "msg"])
        }

        // 3. Existing -c user.name=... / -cuser.email=... in argv are respected
        let skipName = GitIdentityInjector.injectIfNeeded(
            argv: ["-c", "user.name=Custom", "commit", "-m", "hi"],
            repoPath: nil,
            userName: "Ada",
            userEmail: "ada@example.com"
        )
        #expect(skipName == ["-c", "user.email=ada@example.com", "-c", "user.name=Custom", "commit", "-m", "hi"])

        let skipBothInline = GitIdentityInjector.injectIfNeeded(
            argv: ["-cuser.name=A", "-cuser.email=a@b.c", "-C", "/tmp", "commit"],
            repoPath: nil,
            userName: "Ada",
            userEmail: "ada@example.com"
        )
        #expect(skipBothInline == ["-cuser.name=A", "-cuser.email=a@b.c", "-C", "/tmp", "commit"])

        // 4. Standard repo .git/config with partial [user] config skips only configured key
        let standardRepo = root.appendingPathComponent("standard-repo", isDirectory: true)
        let standardGit = standardRepo.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: standardGit, withIntermediateDirectories: true)
        try """
        [core]
            bare = false
        [user]
            name = Repo User
        """.write(to: standardGit.appendingPathComponent("config"), atomically: true, encoding: .utf8)

        let standardInjected = GitIdentityInjector.injectIfNeeded(
            argv: ["commit", "-m", "test"],
            repoPath: standardRepo.path,
            userName: "Global Ada",
            userEmail: "ada@example.com"
        )
        #expect(standardInjected == ["-c", "user.email=ada@example.com", "commit", "-m", "test"])

        // 5. Worktree .git file pointing via relative gitdir + commondir + backslash-continued multiline config
        let mainGitDir = root.appendingPathComponent("main/.git", isDirectory: true)
        let wtGitDir = mainGitDir.appendingPathComponent("worktrees/feat", isDirectory: true)
        let wtCheckout = root.appendingPathComponent("worktrees/feat", isDirectory: true)
        try FileManager.default.createDirectory(at: wtGitDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wtCheckout, withIntermediateDirectories: true)

        try """
        [user]
            name = Shared \\
        Name
            email = shared@example.com
        """.write(to: mainGitDir.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        try "../..\n".write(to: wtGitDir.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)
        try "gitdir: ../../main/.git/worktrees/feat\n".write(
            to: wtCheckout.appendingPathComponent(".git"),
            atomically: true,
            encoding: .utf8
        )

        let worktreeInjected = GitIdentityInjector.injectIfNeeded(
            argv: ["commit", "-m", "wt"],
            repoPath: wtCheckout.path,
            userName: "Global Ada",
            userEmail: "ada@example.com"
        )
        #expect(worktreeInjected == ["commit", "-m", "wt"])
    }

    // MARK: - KnownHostsStore

    @Test("KnownHostsStore lists, ignores comments/blanks, removes single entry, and clears all")
    func knownHostsStoreLifecycle() throws {
        let dir = try makeTempDirectory(prefix: "known-hosts")
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("known_hosts", isDirectory: false)
        let store = KnownHostsStore(fileURL: fileURL)

        // Missing file returns []
        #expect(try store.listEntries().isEmpty)

        // Populate with comments, blanks, and entries (including 3+ token OpenSSH format)
        try """
        # VibeArbor SSH known hosts

        github.com SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s
          # another comment
        gitlab.com SHA256:ROQFvPThGrW4RuWLoL9tq9I9zJ42fK4XywyRtbOz/EQ ssh-ed25519 comment-preserved

        """.write(to: fileURL, atomically: true, encoding: .utf8)

        let entries = try store.listEntries()
        #expect(entries == [
            KnownHostEntry(host: "github.com", fingerprint: "SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s"),
            KnownHostEntry(host: "gitlab.com", fingerprint: "SHA256:ROQFvPThGrW4RuWLoL9tq9I9zJ42fK4XywyRtbOz/EQ"),
        ])

        // Remove single entry preserves remaining valid entries (all tokens) and comments
        try store.removeEntry(entries[0])
        let remaining = try store.listEntries()
        #expect(remaining == [entries[1]])
        let rawAfterRemove = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(rawAfterRemove.contains("# VibeArbor SSH known hosts"))
        #expect(rawAfterRemove.contains("gitlab.com SHA256:ROQFvPThGrW4RuWLoL9tq9I9zJ42fK4XywyRtbOz/EQ ssh-ed25519 comment-preserved"))
        #expect(!rawAfterRemove.contains("github.com"))

        // Clear all empties the store
        try store.clearAll()
        #expect(try store.listEntries().isEmpty)
    }

    // MARK: - MCPServerStore & OmpMCPClient

    @Test("MCPServerStore validates inputs, manages Keychain secrets, writes secret-free mirror, and integrates with OmpMCPClient")
    func mcpServerStoreAndClientIntegration() async throws {
        let dir = try makeTempDirectory(prefix: "mcp-store")
        defer { try? FileManager.default.removeItem(at: dir) }

        let metadataURL = dir.appendingPathComponent("db/mcp-servers.json")
        let ompRoot = dir.appendingPathComponent("omp", isDirectory: true)
        let keychain = InMemoryKeychainStore()
        let store = MCPServerStore(keychain: keychain, metadataFileURL: metadataURL, ompConfigRoot: ompRoot)

        // 1. Rejects stdio transport
        #expect(throws: MCPServerStore.StoreError.stdioUnavailable(OmpMCPClient.stdioUnavailableMessage)) {
            try store.saveServer(
                MCPServerRecord(name: "local", transport: "stdio", url: "https://example.com/mcp"),
                authHeaderValue: nil
            )
        }

        // 2. Rejects plaintext cloud HTTP
        #expect {
            try store.saveServer(
                MCPServerRecord(name: "cloud-http", transport: "http", url: "http://mcp.example.com/mcp"),
                authHeaderValue: nil
            )
        } throws: { error in
            (error as? LLMProviderStore.StoreError) != nil
        }

        // 3. Rejects invalid names & invalid header names
        #expect {
            try store.saveServer(
                MCPServerRecord(name: "bad/name", transport: "http", url: "https://mcp.example.com/mcp"),
                authHeaderValue: nil
            )
        } throws: { error in
            if case .invalidName = error as? MCPServerStore.StoreError { return true }
            return false
        }

        #expect {
            try store.saveServer(
                MCPServerRecord(
                    name: "bad-hdr",
                    transport: "http",
                    url: "https://mcp.example.com/mcp",
                    authHeaderName: "Bad Header:1"
                ),
                authHeaderValue: "secret"
            )
        } throws: { error in
            if case .invalidAuthHeaderName = error as? MCPServerStore.StoreError { return true }
            return false
        }

        // 4. Saves HTTP server with Keychain secret + SSE LAN/Tailscale server
        let httpID = UUID()
        let savedHTTP = try store.saveServer(
            MCPServerRecord(
                id: httpID,
                name: "Linear",
                transport: "http",
                url: "https://mcp.linear.app/mcp",
                authHeaderName: "Authorization"
            ),
            authHeaderValue: "Bearer lin_secret_token_999"
        )
        #expect(savedHTTP.authHeaderKeychainTag == "\(OmpMCPClient.keychainTagPrefix)\(httpID.uuidString).Authorization")
        #expect(store.hasStoredSecret(for: savedHTTP))
        #expect(try keychain.getData(forTag: #require(savedHTTP.authHeaderKeychainTag)) == Data("Bearer lin_secret_token_999".utf8))

        let sseID = UUID()
        let savedSSE = try store.saveServer(
            MCPServerRecord(
                id: sseID,
                name: "MacStudioLAN",
                transport: "sse",
                url: "http://192.168.10.5:8080/sse",
                isLANEndpoint: true,
                allowPlaintextLAN: true
            ),
            authHeaderValue: nil
        )
        #expect(!store.hasStoredSecret(for: savedSSE))

        // 5. Rejects duplicate name (case-insensitive)
        #expect(throws: MCPServerStore.StoreError.duplicateName("linear")) {
            try store.saveServer(
                MCPServerRecord(name: "linear", transport: "http", url: "https://other.example.com/mcp"),
                authHeaderValue: nil
            )
        }

        // 6. Verify mcp.json mirror has enabled servers and strictly ZERO secrets
        let mirrorRaw = try String(contentsOf: store.mirrorFileURL, encoding: .utf8)
        #expect(mirrorRaw.contains("Linear"))
        #expect(mirrorRaw.contains("MacStudioLAN"))
        #expect(!mirrorRaw.contains("lin_secret_token_999"))
        #expect(!mirrorRaw.contains("Authorization"))
        #expect(!mirrorRaw.contains("app.vibearbor.mcp"))

        // 7. Preserves Keychain secret when authHeaderValue == nil on update
        let updatedHTTP = try store.saveServer(
            MCPServerRecord(
                id: httpID,
                name: "Linear-Renamed",
                transport: "http",
                url: "https://mcp.linear.app/mcp",
                authHeaderName: "Authorization"
            ),
            authHeaderValue: nil
        )
        #expect(store.hasStoredSecret(for: updatedHTTP))
        #expect(try keychain.getData(forTag: #require(updatedHTTP.authHeaderKeychainTag)) == Data("Bearer lin_secret_token_999".utf8))

        // 8. Disabling server excludes it from mcp.json mirror
        try store.setEnabled(false, id: sseID)
        let mirrorAfterDisable = try String(contentsOf: store.mirrorFileURL, encoding: .utf8)
        #expect(!mirrorAfterDisable.contains("MacStudioLAN"))
        #expect(mirrorAfterDisable.contains("Linear-Renamed"))
        // Re-enable for augmenter lookup test
        try store.setEnabled(true, id: sseID)

        // 9. OmpMCPClient.resolve merges EndpointSpecAugmenter flags & Keychain tags without overwriting explicit tags
        let transport = M10MockHTTPTransport { request in
            (
                Data(#"{"jsonrpc":"2.0","id":1,"result":{"ok":true}}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            )
        }
        let client = OmpMCPClient(
            keychain: keychain,
            transport: transport,
            endpointSpecAugmenter: { url, kind in
                store.lookupMetadataForEndpoint(url: url, transport: kind)
            }
        )

        // Cloud server spec omits headerKeychainTags -> augmented from store and injected into request
        let resCloud = await client.resolve(
            serverId: "linear",
            spec: MCPServerSpec(transport: "http", url: "https://mcp.linear.app/mcp")
        )
        #expect(resCloud.ok)
        #expect(await client.attach(serverId: "linear", tunnelId: "t1").ok)
        #expect(await client.send(tunnelId: "t1", data: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#).ok)
        let sentReq = try #require(await transport.lastRequest())
        #expect(sentReq.value(forHTTPHeaderField: "Authorization") == "Bearer lin_secret_token_999")

        // Explicit spec tag for same header name (case-insensitive) is NOT overwritten by store augmenter
        let customTag = "app.vibearbor.mcp.explicit.auth"
        try keychain.setData(Data("Bearer explicit_override_111".utf8), forTag: customTag, requireBiometrics: false)
        let resExplicit = await client.resolve(
            serverId: "linear-explicit",
            spec: MCPServerSpec(
                transport: "http",
                url: "https://mcp.linear.app/mcp",
                headerKeychainTags: ["authorization": customTag]
            )
        )
        #expect(resExplicit.ok)
        #expect(await client.attach(serverId: "linear-explicit", tunnelId: "t-exp").ok)
        #expect(await client.send(tunnelId: "t-exp", data: #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#).ok)
        let explicitReq = try #require(await transport.lastRequest())
        #expect(explicitReq.value(forHTTPHeaderField: "authorization") == "Bearer explicit_override_111")
        #expect(explicitReq.value(forHTTPHeaderField: "Authorization") == "Bearer explicit_override_111")

        // LAN SSE server spec omits isLANEndpoint/allowPlaintextLAN -> augmented from store so plaintext LAN succeeds
        let resLAN = await client.resolve(
            serverId: "mac-lan",
            spec: MCPServerSpec(transport: "sse", url: "http://192.168.10.5:8080/sse")
        )
        #expect(resLAN.ok)

        // 10. Deleting auth header or renaming header removes old Keychain secret
        let renamedHeader = try store.saveServer(
            MCPServerRecord(
                id: httpID,
                name: "Linear-Renamed",
                transport: "http",
                url: "https://mcp.linear.app/mcp",
                authHeaderName: "X-API-Key"
            ),
            authHeaderValue: "api_key_abc"
        )
        #expect(try keychain.getData(forTag: #require(updatedHTTP.authHeaderKeychainTag)) == nil)
        #expect(try keychain.getData(forTag: #require(renamedHeader.authHeaderKeychainTag)) == Data("api_key_abc".utf8))

        // 11. deleteServer removes Keychain secret + metadata + mirror entry
        try store.deleteServer(id: httpID)
        #expect(try keychain.getData(forTag: #require(renamedHeader.authHeaderKeychainTag)) == nil)
        let afterDelete = try store.listServers()
        #expect(afterDelete.map(\.id) == [sseID])
        let mirrorAfterDelete = try String(contentsOf: store.mirrorFileURL, encoding: .utf8)
        #expect(!mirrorAfterDelete.contains("Linear-Renamed"))
    }

    @Test("MCPServerStore.testServerConnection runs ephemeral handshake and redacts secrets on error")
    func mcpTestServerConnection() async throws {
        let dir = try makeTempDirectory(prefix: "mcp-test-conn")
        defer { try? FileManager.default.removeItem(at: dir) }

        let keychain = InMemoryKeychainStore()
        let store = MCPServerStore(
            keychain: keychain,
            metadataFileURL: dir.appendingPathComponent("db/mcp-servers.json"),
            ompConfigRoot: dir.appendingPathComponent("omp", isDirectory: true)
        )

        let record = try store.saveServer(
            MCPServerRecord(
                name: "RemoteMCP",
                transport: "http",
                url: "https://mcp.example.com/rpc",
                authHeaderName: "Authorization"
            ),
            authHeaderValue: "Bearer super_secret_token_xyz"
        )

        // 1. Successful initialize
        let okTransport = M10MockHTTPTransport { request in
            let bodyStr = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
            #expect(bodyStr.contains(#""method":"initialize""#))
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer super_secret_token_xyz")
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json", "Mcp-Session-Id": "sess-42"]
            )!
            return (Data(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05"}}"#.utf8), resp)
        }

        let okOutcome = await store.testServerConnection(record, transport: okTransport)
        #expect(okOutcome.ok)
        #expect(okOutcome.sessionId == "sess-42")
        #expect(okOutcome.transport == MCPTransportKind.streamableHTTP.rawValue)

        // 2. Error response leaking secret must have secret redacted
        let leakTransport = M10MockHTTPTransport { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"error":"Rejected Bearer super_secret_token_xyz"}"#.utf8), resp)
        }

        let failOutcome = await store.testServerConnection(record, transport: leakTransport)
        #expect(!failOutcome.ok)
        let errMsg = try #require(failOutcome.error)
        #expect(!errMsg.contains("super_secret_token_xyz"))
        #expect(errMsg.contains("***"))
    }

    // MARK: - LLMProviderStore.reorderProviders

    @Test("LLMProviderStore.reorderProviders reorders providers, appends unlisted ones, and preserves Keychain secrets")
    func llmProviderStoreReorder() throws {
        let dir = try makeTempDirectory(prefix: "llm-reorder")
        defer { try? FileManager.default.removeItem(at: dir) }

        let keychain = InMemoryKeychainStore()
        let store = LLMProviderStore(
            keychain: keychain,
            metadataFileURL: dir.appendingPathComponent("llm-providers.json")
        )

        let p1 = try store.saveProvider(
            LLMProviderConfig(
                kind: .anthropic,
                displayName: "Anthropic",
                baseURL: "https://api.anthropic.com/v1",
                defaultModel: "claude-sonnet-4-5",
                isLANEndpoint: false,
                keychainTag: "app.vibearbor.llm.p1"
            ),
            apiKey: "sk-ant-111"
        )
        let p2 = try store.saveProvider(
            LLMProviderConfig(
                kind: .openAI,
                displayName: "OpenAI",
                baseURL: "https://api.openai.com/v1",
                defaultModel: "gpt-5",
                isLANEndpoint: false,
                keychainTag: "app.vibearbor.llm.p2"
            ),
            apiKey: "sk-oai-222"
        )
        let p3 = try store.saveProvider(
            LLMProviderConfig(
                kind: .googleGemini,
                displayName: "Gemini",
                baseURL: "https://generativelanguage.googleapis.com/v1beta",
                defaultModel: "gemini-2.5-pro",
                isLANEndpoint: false,
                keychainTag: "app.vibearbor.llm.p3"
            ),
            apiKey: "AIza-333"
        )

        // Pass only [p3.id, p1.id] + an unknown UUID -> p2 must be appended at the end
        let reordered = try store.reorderProviders(orderedIDs: [p3.id, UUID(), p1.id, p3.id])
        #expect(reordered.map(\.id) == [p3.id, p1.id, p2.id])
        #expect(try store.listProviders().map(\.id) == [p3.id, p1.id, p2.id])

        // Secrets untouched
        #expect(try store.loadAPIKey(for: p1) == "sk-ant-111")
        #expect(try store.loadAPIKey(for: p2) == "sk-oai-222")
        #expect(try store.loadAPIKey(for: p3) == "AIza-333")
    }

    // MARK: - RuntimeMaintenanceService

    @Test("RuntimeMaintenanceService measures caches without following symlinks and purges isolated directories")
    func runtimeMaintenanceCacheAndPurges() throws {
        let root = try makeTempDirectory(prefix: "maint-cache")
        defer { try? FileManager.default.removeItem(at: root) }

        let container = AppGroupContainer(rootURL: root)
        let layout = try container.prepareDirectoryLayout()

        // Create external target for symlink escape test (must NEVER be counted or deleted)
        let outsideDir = root.appendingPathComponent("outside-target", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let outsideFile = outsideDir.appendingPathComponent("big.bin")
        try Data(repeating: 0xAA, count: 4096).write(to: outsideFile)

        // Populate bunInstallCache + symlink inside it
        try Data(repeating: 0x01, count: 100).write(to: layout.bunInstallCache.appendingPathComponent("pkg-a.tgz"))
        let nestedBun = layout.bunInstallCache.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedBun, withIntermediateDirectories: true)
        try Data(repeating: 0x02, count: 250).write(to: nestedBun.appendingPathComponent("pkg-b.tgz"))
        try FileManager.default.createSymbolicLink(
            at: layout.bunInstallCache.appendingPathComponent("escape-link"),
            withDestinationURL: outsideDir
        )

        // Populate bunPrebundledShims
        try Data(repeating: 0x03, count: 512).write(to: layout.bunPrebundledShims.appendingPathComponent("shims.js"))

        // Populate internalRoot/pglite
        let pgliteRoot = layout.internalRoot.appendingPathComponent("pglite", isDirectory: true)
        try FileManager.default.createDirectory(at: pgliteRoot, withIntermediateDirectories: true)
        try Data(repeating: 0x04, count: 300).write(to: pgliteRoot.appendingPathComponent("pgdata.bin"))

        // Populate .pglite at depth 2 in repos and depth 3 in worktrees; depth 4 must be ignored
        let repoPglite = layout.repos.appendingPathComponent("app/.pglite", isDirectory: true)
        try FileManager.default.createDirectory(at: repoPglite, withIntermediateDirectories: true)
        try Data(repeating: 0x05, count: 150).write(to: repoPglite.appendingPathComponent("db.wal"))

        let wtPglite = layout.worktrees.appendingPathComponent("wt1/sub/.pglite", isDirectory: true)
        try FileManager.default.createDirectory(at: wtPglite, withIntermediateDirectories: true)
        try Data(repeating: 0x06, count: 50).write(to: wtPglite.appendingPathComponent("db.wal"))

        let depth4Pglite = layout.repos.appendingPathComponent("app/a/b/.pglite", isDirectory: true)
        try FileManager.default.createDirectory(at: depth4Pglite, withIntermediateDirectories: true)
        try Data(repeating: 0x07, count: 999).write(to: depth4Pglite.appendingPathComponent("ignored.wal"))

        // Sentinel files in db, omp, repos that must survive all purges
        let dbSentinel = layout.db.appendingPathComponent("sentinel.sqlite")
        try Data("keep-db".utf8).write(to: dbSentinel)
        let ompRoot = layout.internalRoot.appendingPathComponent("omp", isDirectory: true)
        try FileManager.default.createDirectory(at: ompRoot, withIntermediateDirectories: true)
        let ompSentinel = ompRoot.appendingPathComponent("config.json")
        try Data("keep-omp".utf8).write(to: ompSentinel)

        let service = RuntimeMaintenanceService(appGroupContainer: container)
        let summary = service.computeCacheSummary()
        #expect(summary.bunCacheBytes == 350)
        #expect(summary.bunCacheFileCount == 2)
        #expect(summary.prebundledShimsBytes == 512)
        #expect(summary.pgliteDataBytes == 500) // 300 + 150 + 50 (excludes 999 at depth 4 and 4096 outside)
        #expect(summary.pgliteDirectoryCount == 3)

        // Purge Bun cache
        let freedBun = try service.purgeBunCache()
        #expect(freedBun == 350)
        #expect(FileManager.default.fileExists(atPath: layout.bunInstallCache.path))
        #expect(FileManager.default.fileExists(atPath: outsideFile.path)) // symlink target untouched
        #expect(FileManager.default.fileExists(atPath: dbSentinel.path))
        #expect(FileManager.default.fileExists(atPath: ompSentinel.path))
        #expect(FileManager.default.fileExists(atPath: repoPglite.path))

        // Purge PGlite data (removes internalRoot/pglite only, recreates empty)
        let freedPGlite = try service.purgePGliteData()
        #expect(freedPGlite == 300)
        #expect(FileManager.default.fileExists(atPath: pgliteRoot.path))
        #expect(FileManager.default.fileExists(atPath: dbSentinel.path))
        #expect(FileManager.default.fileExists(atPath: ompSentinel.path))

        let afterPurge = service.computeCacheSummary()
        #expect(afterPurge.bunCacheBytes == 0)
        #expect(afterPurge.bunCacheFileCount == 0)
        #expect(afterPurge.prebundledShimsBytes == 512)
        #expect(afterPurge.pgliteDataBytes == 200) // repo + wt .pglite intact
        #expect(afterPurge.pgliteDirectoryCount == 2)
    }

    @Test("RuntimeMaintenanceService builds anonymized diagnostics JSON with zero secrets or local paths")
    func runtimeMaintenanceDiagnosticsReport() async throws {
        let governor = MemoryGovernor(
            physicalMemoryBytes: 16 * 1_073_741_824,
            availableMemoryProvider: { 10 * 1_073_741_824 }
        )
        _ = await governor.acquireSlot(for: "worker-1")

        let telemetryStore = MetricKitTelemetryStore()
        await telemetryStore.recordManualReport(
            cumulativeMemoryResourceLimitExitCount: 2,
            peakMemoryUsageBytes: 1_500_000_000,
            averageSuspendedMemoryBytes: 120_000_000
        )

        let rtkFilter = FallbackRTKOutputFilter(enabled: true)
        _ = rtkFilter.compress(
            command: "git status",
            output: String(repeating: "modified:   file.swift\n", count: 50),
            maxChars: 24_000,
            forceEnable: true
        )

        let auditLog = NetworkAuditLog()
        auditLog.record(
            tool: "web_fetch",
            method: "GET",
            url: "https://user:secret_tok@api.github.com/repos/org/private?token=sk-12345",
            decision: .approved,
            httpStatus: 200
        )
        auditLog.record(
            tool: "curl",
            method: "POST",
            url: "https://api.anthropic.com/v1/messages",
            decision: .approved,
            httpStatus: 200
        )
        // Local path-like host entry must never leak into recentNetworkAuditHosts
        auditLog.record(
            tool: "web_fetch",
            method: "GET",
            url: "/Users/dev/secret-repo/file.txt",
            host: "/Users/dev/secret-repo",
            decision: .denied
        )

        let service = RuntimeMaintenanceService()
        let payload = await service.buildAnonymizedDiagnosticsReport(
            memoryGovernor: governor,
            telemetryStore: telemetryStore,
            rtkFilter: rtkFilter,
            networkAuditLog: auditLog,
            activeDevServerCount: 1,
            appVersion: "1.2.3",
            osVersion: "iPadOS 26.0"
        )

        #expect(payload.appVersion == "1.2.3")
        #expect(payload.osVersion == "iPadOS 26.0")
        #expect(payload.memoryTier == MemoryTier.max16PlusGB.rawValue)
        #expect(payload.activeHeavyWorkers == 1)
        #expect(payload.maxHeavyWorkers == 6)
        #expect(payload.activeDevServerCount == 1)
        #expect(payload.totalJetsamExits == 2)
        #expect(payload.latestPeakMemoryBytes == 1_500_000_000)
        #expect(payload.latestAverageSuspendedBytes == 120_000_000)
        #expect(payload.rtkStats?.enabled == true)
        #expect(payload.rtkStats?.commandsFiltered == 1)
        #expect(payload.networkAuditCount == 3)
        #expect(payload.recentNetworkAuditHosts == ["api.anthropic.com", "api.github.com"])

        let jsonData = try service.encodeDiagnosticsJSON(payload)
        let jsonText = try #require(String(data: jsonData, encoding: .utf8))
        #expect(!jsonText.contains("secret_tok"))
        #expect(!jsonText.contains("sk-12345"))
        #expect(!jsonText.contains("/Users/dev"))
        #expect(!jsonText.contains("repos/org/private"))

        // Non-finite savingsPercent in DiagnosticsRTKSummary must be sanitized before JSON encoding
        let nanPayload = DiagnosticsReportPayload(
            generatedAtISO8601: payload.generatedAtISO8601,
            appVersion: payload.appVersion,
            osVersion: payload.osVersion,
            physicalMemoryBytes: payload.physicalMemoryBytes,
            availableMemoryBytes: payload.availableMemoryBytes,
            memoryTier: payload.memoryTier,
            activeHeavyWorkers: 0,
            maxHeavyWorkers: 2,
            queuedSessions: 0,
            activeDevServerCount: 0,
            totalJetsamExits: 0,
            latestPeakMemoryBytes: 0,
            latestAverageSuspendedBytes: 0,
            rtkStats: DiagnosticsRTKSummary(
                enabled: true,
                commandsFiltered: 1,
                rawChars: 100,
                compressedChars: 50,
                estimatedTokensSaved: 10,
                savingsPercent: .nan
            ),
            networkAuditCount: 0,
            recentNetworkAuditHosts: []
        )
        let sanitizedData = try service.encodeDiagnosticsJSON(nanPayload)
        let decodedSanitized = try JSONDecoder().decode(DiagnosticsReportPayload.self, from: sanitizedData)
        #expect(decodedSanitized.rtkStats?.savingsPercent == 0.0)
    }

    @Test("OmpMCPClient.resolve normalizes trailing slashes, :443, query strings, userinfo rejection, and preserves explicit spec.headers")
    func mcpResolveMatchingAndHeadersPrecedence() async throws {
        let dir = try makeTempDirectory(prefix: "mcp-resolve-match")
        defer { try? FileManager.default.removeItem(at: dir) }

        let keychain = InMemoryKeychainStore()
        let store = MCPServerStore(
            keychain: keychain,
            metadataFileURL: dir.appendingPathComponent("db/mcp-servers.json"),
            ompConfigRoot: dir.appendingPathComponent("omp", isDirectory: true)
        )

        // Reject userinfo in saveServer
        #expect {
            try store.saveServer(
                MCPServerRecord(name: "userinfo", transport: "http", url: "https://user:pass@mcp.example.com/rpc"),
                authHeaderValue: nil
            )
        } throws: { error in
            (error as? LLMProviderStore.StoreError) != nil
        }

        _ = try store.saveServer(
            MCPServerRecord(
                name: "QueryServer",
                transport: "http",
                url: "https://mcp.example.com/rpc/?env=prod",
                authHeaderName: "Authorization"
            ),
            authHeaderValue: "Bearer stored_prod_token"
        )

        // Exact query string + trailing slash + explicit :443 matches
        let matched = store.lookupMetadataForEndpoint(
            url: URL(string: "https://mcp.example.com:443/rpc?env=prod")!,
            transport: .streamableHTTP
        )
        #expect(matched != nil)
        #expect(matched?.headerKeychainTags["Authorization"] != nil)

        // Different or missing query string does NOT match
        #expect(store.lookupMetadataForEndpoint(
            url: URL(string: "https://mcp.example.com/rpc?env=dev")!,
            transport: .streamableHTTP
        ) == nil)
        #expect(store.lookupMetadataForEndpoint(
            url: URL(string: "https://mcp.example.com/rpc")!,
            transport: .streamableHTTP
        ) == nil)

        // Userinfo URL never matches store lookup
        #expect(store.lookupMetadataForEndpoint(
            url: URL(string: "https://user:pass@mcp.example.com/rpc?env=prod")!,
            transport: .streamableHTTP
        ) == nil)

        // Explicit spec.headers for Authorization must NOT be overwritten by store Keychain tag
        let transport = M10MockHTTPTransport { request in
            (
                Data(#"{"jsonrpc":"2.0","id":1,"result":{"ok":true}}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            )
        }
        let client = OmpMCPClient(
            keychain: keychain,
            transport: transport,
            endpointSpecAugmenter: { url, kind in
                store.lookupMetadataForEndpoint(url: url, transport: kind)
            }
        )

        let res = await client.resolve(
            serverId: "qs",
            spec: MCPServerSpec(
                transport: "http",
                url: "https://mcp.example.com:443/rpc?env=prod",
                headers: ["authorization": "Bearer explicit_header_override"]
            )
        )
        #expect(res.ok)
        #expect(await client.attach(serverId: "qs", tunnelId: "t-qs").ok)
        #expect(await client.send(tunnelId: "t-qs", data: #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#).ok)
        let req = try #require(await transport.lastRequest())
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer explicit_header_override")
    }

    @Test("MCPServerStore.testServerConnection times out cleanly on hanging legacy SSE and redacts bare token suffix")
    func mcpTestServerConnectionHangingLegacySSETimeout() async throws {
        let dir = try makeTempDirectory(prefix: "mcp-sse-timeout")
        defer { try? FileManager.default.removeItem(at: dir) }

        let keychain = InMemoryKeychainStore()
        let store = MCPServerStore(
            keychain: keychain,
            metadataFileURL: dir.appendingPathComponent("db/mcp-servers.json"),
            ompConfigRoot: dir.appendingPathComponent("omp", isDirectory: true)
        )

        let record = try store.saveServer(
            MCPServerRecord(
                name: "HangSSE",
                transport: "sse",
                url: "https://hang-sse.example.com/sse",
                authHeaderName: "Authorization"
            ),
            authHeaderValue: "Bearer secret_suffix_123456"
        )

        // 1. Bare token suffix (without "Bearer ") leaked in HTTP error is redacted
        let bareLeakTransport = M10MockHTTPTransport { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"error":"Denied token secret_suffix_123456"}"#.utf8), resp)
        }
        let bareLeakOutcome = await store.testServerConnection(
            MCPServerRecord(
                id: record.id,
                name: "HangHTTP",
                transport: "http",
                url: "https://hang-sse.example.com/mcp",
                authHeaderName: "Authorization",
                authHeaderKeychainTag: record.authHeaderKeychainTag
            ),
            transport: bareLeakTransport
        )
        #expect(!bareLeakOutcome.ok)
        let bareErr = try #require(bareLeakOutcome.error)
        #expect(!bareErr.contains("secret_suffix_123456"))
        #expect(bareErr.contains("***"))

        // 2. Hanging legacy SSE stream must time out within bounded timeout without deadlocking
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [M10HangingSSEProtocol.self]
        let session = URLSession(configuration: config)

        let clockStart = ContinuousClock.now
        let timeoutOutcome = await store.testServerConnection(
            record,
            urlSession: session,
            timeoutSeconds: 0.15
        )
        let elapsed = ContinuousClock.now - clockStart
        #expect(!timeoutOutcome.ok)
        #expect(timeoutOutcome.error?.contains("timed out") == true)
        #expect(elapsed < .seconds(3))
    }

    // MARK: - Keychain Attribute-Only Checks & Override Auth Header Testing

    @Test("hasStoredSecret and hasStoredAPIKey inspect Keychain attributes via listTags without calling getData")
    func keychainPresenceChecksAvoidGetData() throws {
        let dir = try makeTempDirectory(prefix: "keychain-spy")
        defer { try? FileManager.default.removeItem(at: dir) }

        let spy = M10SpyKeychainStore()
        let llmStore = LLMProviderStore(
            keychain: spy,
            metadataFileURL: dir.appendingPathComponent("llm-providers.json")
        )
        let mcpStore = MCPServerStore(
            keychain: spy,
            metadataFileURL: dir.appendingPathComponent("mcp-servers.json"),
            ompConfigRoot: dir.appendingPathComponent("omp", isDirectory: true)
        )

        let providerWithKey = try llmStore.saveProvider(
            LLMProviderConfig(
                kind: .anthropic,
                displayName: "Anthropic",
                baseURL: "https://api.anthropic.com/v1",
                defaultModel: "claude-sonnet-4-5",
                isLANEndpoint: false,
                keychainTag: "app.vibearbor.llm.spy-with-key"
            ),
            apiKey: "sk-ant-biometric-secret",
            requireBiometrics: true
        )
        let providerWithoutKey = try llmStore.saveProvider(
            LLMProviderConfig(
                kind: .customOpenAILAN,
                displayName: "Ollama",
                baseURL: "http://127.0.0.1:11434/v1",
                defaultModel: "llama3.3",
                isLANEndpoint: true,
                keychainTag: "app.vibearbor.llm.spy-no-key",
                allowPlaintextLAN: true
            ),
            apiKey: nil
        )
        let emptyTagProvider = LLMProviderConfig(
            kind: .openAI,
            displayName: "EmptyTag",
            baseURL: "https://api.openai.com/v1",
            defaultModel: "gpt-5",
            isLANEndpoint: false,
            keychainTag: ""
        )

        let mcpWithSecret = try mcpStore.saveServer(
            MCPServerRecord(
                name: "AuthMCP",
                transport: "http",
                url: "https://mcp.example.com/rpc",
                authHeaderName: "Authorization"
            ),
            authHeaderValue: "Bearer mcp_biometric_secret",
            requireBiometrics: true
        )
        let mcpWithoutSecret = try mcpStore.saveServer(
            MCPServerRecord(
                name: "NoAuthMCP",
                transport: "http",
                url: "https://public-mcp.example.com/rpc"
            ),
            authHeaderValue: nil
        )
        let mcpHeaderNoTag = MCPServerRecord(
            name: "UnsetTagMCP",
            transport: "http",
            url: "https://unset-mcp.example.com/rpc",
            authHeaderName: "X-API-Key",
            authHeaderKeychainTag: nil
        )

        // Enable strict failure if getData is invoked anywhere during presence checks
        spy.resetCounts()
        spy.failOnGetData = true

        #expect(llmStore.hasStoredAPIKey(for: providerWithKey) == true)
        #expect(llmStore.hasStoredAPIKey(for: providerWithoutKey) == false)
        #expect(llmStore.hasStoredAPIKey(for: emptyTagProvider) == false)

        #expect(mcpStore.hasStoredSecret(for: mcpWithSecret) == true)
        #expect(mcpStore.hasStoredSecret(for: mcpWithoutSecret) == false)
        #expect(mcpStore.hasStoredSecret(for: mcpHeaderNoTag) == false)

        #expect(spy.getDataCallCount == 0)
        #expect(spy.listTagsCallCount >= 4)
    }

    @Test("MCPServerStore.testServerConnection supports overrideAuthHeaderValue without persisting and redacts override secrets")
    func mcpTestServerConnectionWithOverrideAuthHeader() async throws {
        let dir = try makeTempDirectory(prefix: "mcp-override-auth")
        defer { try? FileManager.default.removeItem(at: dir) }

        let spy = M10SpyKeychainStore()
        let store = MCPServerStore(
            keychain: spy,
            metadataFileURL: dir.appendingPathComponent("db/mcp-servers.json"),
            ompConfigRoot: dir.appendingPathComponent("omp", isDirectory: true)
        )

        let record = try store.saveServer(
            MCPServerRecord(
                name: "OverrideMCP",
                transport: "http",
                url: "https://mcp.example.com/rpc",
                authHeaderName: "Authorization"
            ),
            authHeaderValue: "Bearer saved_keychain_secret_000"
        )

        // 1. Non-empty override injects unsaved secret in-memory without reading/mutating persistent Keychain
        spy.resetCounts()
        spy.failOnGetData = true

        let overrideOKTransport = M10MockHTTPTransport { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer unsaved_override_secret_777")
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json", "Mcp-Session-Id": "sess-override"]
            )!
            return (Data(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05"}}"#.utf8), resp)
        }

        let overrideOKOutcome = await store.testServerConnection(
            record,
            overrideAuthHeaderValue: "Bearer unsaved_override_secret_777",
            transport: overrideOKTransport
        )
        #expect(overrideOKOutcome.ok)
        #expect(overrideOKOutcome.sessionId == "sess-override")
        #expect(spy.getDataCallCount == 0)
        #expect(spy.setDataCallCount == 0)

        // Verify persisted Keychain secret was NOT overwritten
        spy.failOnGetData = false
        let savedTag = try #require(record.authHeaderKeychainTag)
        let persistedData = try #require(try spy.getData(forTag: savedTag))
        #expect(String(data: persistedData, encoding: .utf8) == "Bearer saved_keychain_secret_000")

        // 2. Non-empty override secret (and its >=8-char token suffix) is redacted from error messages
        let overrideLeakTransport = M10MockHTTPTransport { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (
                Data(#"{"error":"Rejected Bearer unsaved_override_secret_777 and suffix unsaved_override_secret_777"}"#.utf8),
                resp
            )
        }
        let overrideLeakOutcome = await store.testServerConnection(
            record,
            overrideAuthHeaderValue: "Bearer unsaved_override_secret_777",
            transport: overrideLeakTransport
        )
        #expect(!overrideLeakOutcome.ok)
        let leakError = try #require(overrideLeakOutcome.error)
        #expect(!leakError.contains("unsaved_override_secret_777"))
        #expect(!leakError.contains("Bearer unsaved_override_secret_777"))
        #expect(leakError.contains("***"))

        // 3. Empty string "" override clears auth header and does NOT read Keychain
        spy.resetCounts()
        spy.failOnGetData = true
        let clearTransport = M10MockHTTPTransport { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (Data(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2024-11-05"}}"#.utf8), resp)
        }
        let clearOutcome = await store.testServerConnection(
            record,
            overrideAuthHeaderValue: "",
            transport: clearTransport
        )
        #expect(clearOutcome.ok)
        #expect(spy.getDataCallCount == 0)
        #expect(spy.setDataCallCount == 0)
    }
}

private final class M10SpyKeychainStore: KeychainStoring, @unchecked Sendable {
    private let backing = InMemoryKeychainStore()
    private let lock = NSLock()
    private var _getDataCallCount = 0
    private var _listTagsCallCount = 0
    private var _setDataCallCount = 0
    private var _deleteDataCallCount = 0
    private var _failOnGetData = false

    var getDataCallCount: Int { lock.withLock { _getDataCallCount } }
    var listTagsCallCount: Int { lock.withLock { _listTagsCallCount } }
    var setDataCallCount: Int { lock.withLock { _setDataCallCount } }
    var deleteDataCallCount: Int { lock.withLock { _deleteDataCallCount } }
    var failOnGetData: Bool {
        get { lock.withLock { _failOnGetData } }
        set { lock.withLock { _failOnGetData = newValue } }
    }

    func resetCounts() {
        lock.withLock {
            _getDataCallCount = 0
            _listTagsCallCount = 0
            _setDataCallCount = 0
            _deleteDataCallCount = 0
        }
    }

    func setData(_ data: Data, forTag tag: String, requireBiometrics: Bool) throws {
        lock.withLock { _setDataCallCount += 1 }
        try backing.setData(data, forTag: tag, requireBiometrics: requireBiometrics)
    }

    func getData(forTag tag: String) throws -> Data? {
        let shouldFail = lock.withLock {
            _getDataCallCount += 1
            return _failOnGetData
        }
        if shouldFail {
            throw KeychainStoreError.unhandledStatus(-25293)
        }
        return try backing.getData(forTag: tag)
    }

    func deleteData(forTag tag: String) throws {
        lock.withLock { _deleteDataCallCount += 1 }
        try backing.deleteData(forTag: tag)
    }

    func listTags(prefix: String) throws -> [String] {
        lock.withLock { _listTagsCallCount += 1 }
        return try backing.listTags(prefix: prefix)
    }
}

private final class M10HangingSSEProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        // Intentionally never sends `event: endpoint` or completes, simulating a hanging SSE stream.
    }

    override func stopLoading() {}
}

private actor M10MockHTTPTransport: HTTPTransport {
    private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private var recordedRequests: [URLRequest] = []

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        recordedRequests.append(request)
        return try await handler(request)
    }

    func lastRequest() -> URLRequest? {
        recordedRequests.last
    }
}
