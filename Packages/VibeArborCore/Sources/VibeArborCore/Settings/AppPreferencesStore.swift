import Foundation
import Observation
import VibeArborContracts

/// Thread-safe `UserDefaults` persistence backing for `AppPreferencesStore`.
public final class AppPreferencesBacking: @unchecked Sendable {
    public static let keyPrefix = "vibearbor.prefs."

    public enum Keys {
        public static let appearanceMode = "\(keyPrefix)appearanceMode"
        public static let keepAwakeDuringAgentRuns = "\(keyPrefix)keepAwakeDuringAgentRuns"
        public static let terminalFont = "\(keyPrefix)terminalFont"
        public static let terminalFontSize = "\(keyPrefix)terminalFontSize"
        public static let editorFont = "\(keyPrefix)editorFont"
        public static let editorFontSize = "\(keyPrefix)editorFontSize"
        public static let defaultDevServerAllowLAN = "\(keyPrefix)defaultDevServerAllowLAN"
        public static let ompStatuslineEnabled = "\(keyPrefix)ompStatuslineEnabled"
        public static let ompShowThinkingBlocks = "\(keyPrefix)ompShowThinkingBlocks"
        public static let ompSessionWarnCostUSD = "\(keyPrefix)ompSessionWarnCostUSD"
        public static let ompSessionMaxCostUSD = "\(keyPrefix)ompSessionMaxCostUSD"
        public static let gitUserName = "\(keyPrefix)gitUserName"
        public static let gitUserEmail = "\(keyPrefix)gitUserEmail"
        public static let editorFormatter = "\(keyPrefix)editorFormatter"
        public static let editorFormatOnSave = "\(keyPrefix)editorFormatOnSave"
        public static let terminalOptionAsMetaKey = "\(keyPrefix)terminalOptionAsMetaKey"
        public static let editorCopilotEnabled = "\(keyPrefix)editorCopilotEnabled"
        public static let editorCopilotModel = "\(keyPrefix)editorCopilotModel"
        public static let editorCopilotDebounceMs = "\(keyPrefix)editorCopilotDebounceMs"
        public static let editorCopilotBlockSensitiveFiles = "\(keyPrefix)editorCopilotBlockSensitiveFiles"
        public static let editorInlineAIProviderID = "\(keyPrefix)editorInlineAIProviderID"
        public static let cloudAIDataConsentGranted = "\(keyPrefix)cloudAIDataConsentGranted"
        public static let consentedCloudAIHosts = "\(keyPrefix)consentedCloudAIHosts"
        public static let lastSelectedProviderID = "\(keyPrefix)lastSelectedProviderID"
        public static let lastSelectedModelID = "\(keyPrefix)lastSelectedModelID"
        public static let rightSidebarWidthFraction = "\(keyPrefix)rightSidebarWidthFraction"
        public static let leftSidebarWidth = "\(keyPrefix)leftSidebarWidth"

        public static let all: [String] = [
            appearanceMode,
            keepAwakeDuringAgentRuns,
            terminalFont,
            terminalFontSize,
            editorFont,
            editorFontSize,
            defaultDevServerAllowLAN,
            ompStatuslineEnabled,
            ompShowThinkingBlocks,
            ompSessionWarnCostUSD,
            ompSessionMaxCostUSD,
            gitUserName,
            gitUserEmail,
            editorFormatter,
            editorFormatOnSave,
            terminalOptionAsMetaKey,
            editorCopilotEnabled,
            editorCopilotModel,
            editorCopilotDebounceMs,
            editorCopilotBlockSensitiveFiles,
            editorInlineAIProviderID,
            cloudAIDataConsentGranted,
            consentedCloudAIHosts,
            lastSelectedProviderID,
            lastSelectedModelID,
            rightSidebarWidthFraction,
            leftSidebarWidth,
        ]
    }

    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func loadSnapshot() -> AppSettingsSnapshot {
        lock.withLock {
            loadSnapshotUnlocked()
        }
    }

    public func saveSnapshot(_ snapshot: AppSettingsSnapshot) {
        let clamped = AppSettingsSnapshot(
            appearanceMode: snapshot.appearanceMode,
            keepAwakeDuringAgentRuns: snapshot.keepAwakeDuringAgentRuns,
            terminalFont: snapshot.terminalFont,
            terminalFontSize: snapshot.terminalFontSize,
            editorFont: snapshot.editorFont,
            editorFontSize: snapshot.editorFontSize,
            defaultDevServerAllowLAN: snapshot.defaultDevServerAllowLAN,
            ompStatuslineEnabled: snapshot.ompStatuslineEnabled,
            ompShowThinkingBlocks: snapshot.ompShowThinkingBlocks,
            ompSessionWarnCostUSD: snapshot.ompSessionWarnCostUSD,
            ompSessionMaxCostUSD: snapshot.ompSessionMaxCostUSD,
            gitUserName: snapshot.gitUserName,
            gitUserEmail: snapshot.gitUserEmail,
            editorFormatter: snapshot.editorFormatter,
            editorFormatOnSave: snapshot.editorFormatOnSave,
            terminalOptionAsMetaKey: snapshot.terminalOptionAsMetaKey,
            editorCopilotEnabled: snapshot.editorCopilotEnabled,
            editorCopilotModel: snapshot.editorCopilotModel,
            editorCopilotDebounceMs: snapshot.editorCopilotDebounceMs,
            editorCopilotBlockSensitiveFiles: snapshot.editorCopilotBlockSensitiveFiles,
            editorInlineAIProviderID: snapshot.editorInlineAIProviderID,
            cloudAIDataConsentGranted: snapshot.cloudAIDataConsentGranted,
            consentedCloudAIHosts: snapshot.consentedCloudAIHosts
        )

        lock.withLock {
            defaults.set(clamped.appearanceMode.rawValue, forKey: Keys.appearanceMode)
            defaults.set(clamped.keepAwakeDuringAgentRuns, forKey: Keys.keepAwakeDuringAgentRuns)
            defaults.set(clamped.terminalFont.rawValue, forKey: Keys.terminalFont)
            defaults.set(clamped.terminalFontSize, forKey: Keys.terminalFontSize)
            defaults.set(clamped.editorFont.rawValue, forKey: Keys.editorFont)
            defaults.set(clamped.editorFontSize, forKey: Keys.editorFontSize)
            defaults.set(clamped.defaultDevServerAllowLAN, forKey: Keys.defaultDevServerAllowLAN)
            defaults.set(clamped.ompStatuslineEnabled, forKey: Keys.ompStatuslineEnabled)
            defaults.set(clamped.ompShowThinkingBlocks, forKey: Keys.ompShowThinkingBlocks)
            defaults.set(clamped.ompSessionWarnCostUSD, forKey: Keys.ompSessionWarnCostUSD)
            defaults.set(clamped.ompSessionMaxCostUSD, forKey: Keys.ompSessionMaxCostUSD)
            defaults.set(clamped.gitUserName, forKey: Keys.gitUserName)
            defaults.set(clamped.gitUserEmail, forKey: Keys.gitUserEmail)
            defaults.set(clamped.editorFormatter.rawValue, forKey: Keys.editorFormatter)
            defaults.set(clamped.editorFormatOnSave, forKey: Keys.editorFormatOnSave)
            defaults.set(clamped.terminalOptionAsMetaKey, forKey: Keys.terminalOptionAsMetaKey)
            defaults.set(clamped.editorCopilotEnabled, forKey: Keys.editorCopilotEnabled)
            defaults.set(clamped.editorCopilotModel, forKey: Keys.editorCopilotModel)
            defaults.set(clamped.editorCopilotDebounceMs, forKey: Keys.editorCopilotDebounceMs)
            defaults.set(clamped.editorCopilotBlockSensitiveFiles, forKey: Keys.editorCopilotBlockSensitiveFiles)
            defaults.set(clamped.editorInlineAIProviderID, forKey: Keys.editorInlineAIProviderID)
            defaults.set(clamped.cloudAIDataConsentGranted, forKey: Keys.cloudAIDataConsentGranted)
            defaults.set(clamped.consentedCloudAIHosts, forKey: Keys.consentedCloudAIHosts)
        }
    }

    @discardableResult
    public func resetToDefaults() -> AppSettingsSnapshot {
        lock.withLock {
            for key in Keys.all {
                defaults.removeObject(forKey: key)
            }
            return AppSettingsSnapshot()
        }
    }

    public func setAppearanceMode(_ mode: AppAppearanceMode) {
        lock.withLock {
            defaults.set(mode.rawValue, forKey: Keys.appearanceMode)
        }
    }

    public func setKeepAwakeDuringAgentRuns(_ enabled: Bool) {
        lock.withLock {
            defaults.set(enabled, forKey: Keys.keepAwakeDuringAgentRuns)
        }
    }

    public func setTerminalFont(_ font: TerminalFontChoice) {
        lock.withLock {
            defaults.set(font.rawValue, forKey: Keys.terminalFont)
        }
    }

    @discardableResult
    public func setTerminalFontSize(_ size: Double) -> Double {
        let clamped = AppSettingsSnapshot.clampFontSize(size, fallback: 13.5)
        lock.withLock {
            defaults.set(clamped, forKey: Keys.terminalFontSize)
        }
        return clamped
    }

    @discardableResult
    public func setEditorFontSize(_ size: Double) -> Double {
        let clamped = AppSettingsSnapshot.clampFontSize(size, fallback: 13.5)
        lock.withLock {
            defaults.set(clamped, forKey: Keys.editorFontSize)
        }
        return clamped
    }

    public func setEditorFont(_ font: EditorFontChoice) {
        lock.withLock {
            defaults.set(font.rawValue, forKey: Keys.editorFont)
        }
    }

    public func setDefaultDevServerAllowLAN(_ allow: Bool) {
        lock.withLock {
            defaults.set(allow, forKey: Keys.defaultDevServerAllowLAN)
        }
    }

    public func setOmpStatuslineEnabled(_ enabled: Bool) {
        lock.withLock {
            defaults.set(enabled, forKey: Keys.ompStatuslineEnabled)
        }
    }

    public func setOmpShowThinkingBlocks(_ show: Bool) {
        lock.withLock {
            defaults.set(show, forKey: Keys.ompShowThinkingBlocks)
        }
    }

    @discardableResult
    public func setOmpSessionWarnCostUSD(_ cost: Double) -> Double {
        lock.withLock {
            let maxCost = AppSettingsSnapshot.clampSessionCostUSD(
                readDouble(forKey: Keys.ompSessionMaxCostUSD, default: 25.0),
                fallback: 25.0
            )
            let rawWarn = AppSettingsSnapshot.clampSessionCostUSD(cost, fallback: 5.0)
            let clamped = maxCost > 0 ? min(rawWarn, maxCost) : rawWarn
            defaults.set(clamped, forKey: Keys.ompSessionWarnCostUSD)
            return clamped
        }
    }

    @discardableResult
    public func setOmpSessionMaxCostUSD(_ cost: Double) -> Double {
        setOmpSessionMaxCostUSDWithWarnSync(cost).maxCost
    }

    @discardableResult
    public func setOmpSessionMaxCostUSDWithWarnSync(_ cost: Double) -> (maxCost: Double, warnCost: Double) {
        lock.withLock {
            let clampedMax = AppSettingsSnapshot.clampSessionCostUSD(cost, fallback: 25.0)
            defaults.set(clampedMax, forKey: Keys.ompSessionMaxCostUSD)
            let currentWarn = AppSettingsSnapshot.clampSessionCostUSD(
                readDouble(forKey: Keys.ompSessionWarnCostUSD, default: 5.0),
                fallback: 5.0
            )
            let syncedWarn = clampedMax > 0 ? min(currentWarn, clampedMax) : currentWarn
            if syncedWarn != currentWarn || defaults.object(forKey: Keys.ompSessionWarnCostUSD) != nil {
                defaults.set(syncedWarn, forKey: Keys.ompSessionWarnCostUSD)
            }
            return (clampedMax, syncedWarn)
        }
    }

    @discardableResult
    public func setGitUserName(_ name: String) -> String {
        let sanitized = AppSettingsSnapshot.sanitizeGitIdentityValue(name)
        lock.withLock {
            defaults.set(sanitized, forKey: Keys.gitUserName)
        }
        return sanitized
    }

    @discardableResult
    public func setGitUserEmail(_ email: String) -> String {
        let sanitized = AppSettingsSnapshot.sanitizeGitIdentityValue(email)
        lock.withLock {
            defaults.set(sanitized, forKey: Keys.gitUserEmail)
        }
        return sanitized
    }

    public func setEditorFormatter(_ formatter: EditorFormatterPreference) {
        lock.withLock {
            defaults.set(formatter.rawValue, forKey: Keys.editorFormatter)
        }
    }

    public func setEditorFormatOnSave(_ enabled: Bool) {
        lock.withLock {
            defaults.set(enabled, forKey: Keys.editorFormatOnSave)
        }
    }

    public func setTerminalOptionAsMetaKey(_ enabled: Bool) {
        lock.withLock {
            defaults.set(enabled, forKey: Keys.terminalOptionAsMetaKey)
        }
    }

    public func setEditorCopilotEnabled(_ enabled: Bool) {
        lock.withLock {
            defaults.set(enabled, forKey: Keys.editorCopilotEnabled)
        }
    }

    @discardableResult
    public func setEditorCopilotModel(_ model: String) -> String {
        let sanitized = AppSettingsSnapshot.sanitizeCopilotModel(model)
        lock.withLock {
            defaults.set(sanitized, forKey: Keys.editorCopilotModel)
        }
        return sanitized
    }

    @discardableResult
    public func setEditorCopilotDebounceMs(_ ms: Int) -> Int {
        let clamped = AppSettingsSnapshot.clampCopilotDebounceMs(ms)
        lock.withLock {
            defaults.set(clamped, forKey: Keys.editorCopilotDebounceMs)
        }
        return clamped
    }

    public func setEditorCopilotBlockSensitiveFiles(_ block: Bool) {
        lock.withLock {
            defaults.set(block, forKey: Keys.editorCopilotBlockSensitiveFiles)
        }
    }

    @discardableResult
    public func setEditorInlineAIProviderID(_ providerID: String) -> String {
        let sanitized = AppSettingsSnapshot.sanitizeGitIdentityValue(providerID)
        lock.withLock {
            defaults.set(sanitized, forKey: Keys.editorInlineAIProviderID)
        }
        return sanitized
    }

    public func setCloudAIDataConsentGranted(_ granted: Bool) {
        lock.withLock {
            defaults.set(granted, forKey: Keys.cloudAIDataConsentGranted)
        }
    }

    @discardableResult
    public func setConsentedCloudAIHosts(_ hosts: [String]) -> [String] {
        let sanitized = AppSettingsSnapshot.sanitizeConsentedCloudAIHosts(hosts)
        lock.withLock {
            defaults.set(sanitized, forKey: Keys.consentedCloudAIHosts)
        }
        return sanitized
    }

    public static func normalizedConsentHost(from rawURL: String) -> String? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        if let host = URLComponents(string: trimmed)?.host, !host.isEmpty {
            return host.lowercased()
        }
        if !trimmed.contains("://"),
           let host = URLComponents(string: "https://\(trimmed)")?.host,
           !host.isEmpty
        {
            return host.lowercased()
        }
        return nil
    }

    public func hasCloudAIConsent(forHost host: String) -> Bool {
        guard let normalized = Self.normalizedConsentHost(from: host) else {
            return false
        }
        return lock.withLock {
            guard readBool(forKey: Keys.cloudAIDataConsentGranted, default: false) else {
                return false
            }
            let hosts = AppSettingsSnapshot.sanitizeConsentedCloudAIHosts(
                defaults.stringArray(forKey: Keys.consentedCloudAIHosts) ?? []
            )
            return hosts.contains(normalized)
        }
    }

    public func hasCloudAIConsent(forProvider provider: LLMProviderConfig) -> Bool {
        if provider.isLANEndpoint {
            return true
        }
        guard let host = Self.normalizedConsentHost(from: provider.baseURL) else {
            return false
        }
        return hasCloudAIConsent(forHost: host)
    }

    public func grantCloudAIConsent(forHost host: String) {
        guard let normalized = Self.normalizedConsentHost(from: host) else {
            return
        }
        lock.withLock {
            var hosts = Set(
                AppSettingsSnapshot.sanitizeConsentedCloudAIHosts(
                    defaults.stringArray(forKey: Keys.consentedCloudAIHosts) ?? []
                )
            )
            hosts.insert(normalized)
            defaults.set(hosts.sorted(), forKey: Keys.consentedCloudAIHosts)
            defaults.set(true, forKey: Keys.cloudAIDataConsentGranted)
        }
    }

    public func revokeAllCloudAIConsent() {
        lock.withLock {
            defaults.set([String](), forKey: Keys.consentedCloudAIHosts)
            defaults.set(false, forKey: Keys.cloudAIDataConsentGranted)
        }
    }

    public func lastSelectedProviderID() -> String? {
        lock.withLock {
            Self.sanitizeOptionalSelection(defaults.string(forKey: Keys.lastSelectedProviderID))
        }
    }

    @discardableResult
    public func setLastSelectedProviderID(_ providerID: String?) -> String? {
        let sanitized = Self.sanitizeOptionalSelection(providerID)
        lock.withLock {
            if let sanitized {
                defaults.set(sanitized, forKey: Keys.lastSelectedProviderID)
            } else {
                defaults.removeObject(forKey: Keys.lastSelectedProviderID)
            }
        }
        return sanitized
    }

    public func lastSelectedModelID() -> String? {
        lock.withLock {
            Self.sanitizeOptionalSelection(defaults.string(forKey: Keys.lastSelectedModelID))
        }
    }

    @discardableResult
    public func setLastSelectedModelID(_ modelID: String?) -> String? {
        let sanitized = Self.sanitizeOptionalSelection(modelID)
        lock.withLock {
            if let sanitized {
                defaults.set(sanitized, forKey: Keys.lastSelectedModelID)
            } else {
                defaults.removeObject(forKey: Keys.lastSelectedModelID)
            }
        }
        return sanitized
    }

    public func rightSidebarWidthFraction() -> Double {
        lock.withLock {
            Self.clampSidebarWidthFraction(
                readDouble(
                    forKey: Keys.rightSidebarWidthFraction,
                    default: SplitPaneTreeEngine.defaultSidebarWidthFraction
                )
            )
        }
    }

    @discardableResult
    public func setRightSidebarWidthFraction(_ fraction: Double) -> Double {
        let clamped = Self.clampSidebarWidthFraction(fraction)
        lock.withLock {
            defaults.set(clamped, forKey: Keys.rightSidebarWidthFraction)
        }
        return clamped
    }

    private static func clampSidebarWidthFraction(_ raw: Double) -> Double {
        guard raw.isFinite else {
            return SplitPaneTreeEngine.defaultSidebarWidthFraction
        }
        return min(
            SplitPaneTreeEngine.maximumSidebarWidthFraction,
            max(SplitPaneTreeEngine.minimumSidebarWidthFraction, raw)
        )
    }

    public func leftSidebarWidth() -> Double {
        lock.withLock {
            Self.clampLeftSidebarWidth(
                readDouble(
                    forKey: Keys.leftSidebarWidth,
                    default: Double(SplitPaneTreeEngine.defaultLeftSidebarWidth)
                )
            )
        }
    }

    @discardableResult
    public func setLeftSidebarWidth(_ width: Double) -> Double {
        let clamped = Self.clampLeftSidebarWidth(width)
        lock.withLock {
            defaults.set(clamped, forKey: Keys.leftSidebarWidth)
        }
        return clamped
    }

    private static func clampLeftSidebarWidth(_ raw: Double) -> Double {
        guard raw.isFinite else {
            return Double(SplitPaneTreeEngine.defaultLeftSidebarWidth)
        }
        return min(
            Double(SplitPaneTreeEngine.maximumLeftSidebarWidth),
            max(Double(SplitPaneTreeEngine.minimumLeftSidebarWidth), raw)
        )
    }

    private static func sanitizeOptionalSelection(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let sanitized = AppSettingsSnapshot.sanitizeGitIdentityValue(raw)
        return sanitized.isEmpty ? nil : sanitized
    }

    // MARK: - Private

    private func loadSnapshotUnlocked() -> AppSettingsSnapshot {
        let defaultsSnap = AppSettingsSnapshot()

        let appearanceMode: AppAppearanceMode = {
            guard let raw = defaults.string(forKey: Keys.appearanceMode),
                  let parsed = AppAppearanceMode(rawValue: raw)
            else {
                return defaultsSnap.appearanceMode
            }
            return parsed
        }()

        let terminalFont: TerminalFontChoice = {
            guard let raw = defaults.string(forKey: Keys.terminalFont),
                  let parsed = TerminalFontChoice(rawValue: raw)
            else {
                return defaultsSnap.terminalFont
            }
            return parsed
        }()

        let editorFont: EditorFontChoice = {
            guard let raw = defaults.string(forKey: Keys.editorFont),
                  let parsed = EditorFontChoice(rawValue: raw)
            else {
                return defaultsSnap.editorFont
            }
            return parsed
        }()

        let editorFormatter: EditorFormatterPreference = {
            guard let raw = defaults.string(forKey: Keys.editorFormatter),
                  let parsed = EditorFormatterPreference(rawValue: raw)
            else {
                return defaultsSnap.editorFormatter
            }
            return parsed
        }()

        return AppSettingsSnapshot(
            appearanceMode: appearanceMode,
            keepAwakeDuringAgentRuns: readBool(forKey: Keys.keepAwakeDuringAgentRuns, default: defaultsSnap.keepAwakeDuringAgentRuns),
            terminalFont: terminalFont,
            terminalFontSize: readDouble(forKey: Keys.terminalFontSize, default: defaultsSnap.terminalFontSize),
            editorFont: editorFont,
            editorFontSize: readDouble(forKey: Keys.editorFontSize, default: defaultsSnap.editorFontSize),
            defaultDevServerAllowLAN: readBool(forKey: Keys.defaultDevServerAllowLAN, default: defaultsSnap.defaultDevServerAllowLAN),
            ompStatuslineEnabled: readBool(forKey: Keys.ompStatuslineEnabled, default: defaultsSnap.ompStatuslineEnabled),
            ompShowThinkingBlocks: readBool(forKey: Keys.ompShowThinkingBlocks, default: defaultsSnap.ompShowThinkingBlocks),
            ompSessionWarnCostUSD: readDouble(forKey: Keys.ompSessionWarnCostUSD, default: defaultsSnap.ompSessionWarnCostUSD),
            ompSessionMaxCostUSD: readDouble(forKey: Keys.ompSessionMaxCostUSD, default: defaultsSnap.ompSessionMaxCostUSD),
            gitUserName: defaults.string(forKey: Keys.gitUserName) ?? defaultsSnap.gitUserName,
            gitUserEmail: defaults.string(forKey: Keys.gitUserEmail) ?? defaultsSnap.gitUserEmail,
            editorFormatter: editorFormatter,
            editorFormatOnSave: readBool(forKey: Keys.editorFormatOnSave, default: defaultsSnap.editorFormatOnSave),
            terminalOptionAsMetaKey: readBool(forKey: Keys.terminalOptionAsMetaKey, default: defaultsSnap.terminalOptionAsMetaKey),
            editorCopilotEnabled: readBool(forKey: Keys.editorCopilotEnabled, default: defaultsSnap.editorCopilotEnabled),
            editorCopilotModel: defaults.string(forKey: Keys.editorCopilotModel) ?? defaultsSnap.editorCopilotModel,
            editorCopilotDebounceMs: readInt(forKey: Keys.editorCopilotDebounceMs, default: defaultsSnap.editorCopilotDebounceMs),
            editorCopilotBlockSensitiveFiles: readBool(
                forKey: Keys.editorCopilotBlockSensitiveFiles,
                default: defaultsSnap.editorCopilotBlockSensitiveFiles
            ),
            editorInlineAIProviderID: defaults.string(forKey: Keys.editorInlineAIProviderID) ?? defaultsSnap.editorInlineAIProviderID,
            cloudAIDataConsentGranted: readBool(
                forKey: Keys.cloudAIDataConsentGranted,
                default: defaultsSnap.cloudAIDataConsentGranted
            ),
            consentedCloudAIHosts: defaults.stringArray(forKey: Keys.consentedCloudAIHosts) ?? defaultsSnap.consentedCloudAIHosts
        )
    }

    private func readBool(forKey key: String, default fallback: Bool) -> Bool {
        guard defaults.object(forKey: key) != nil else {
            return fallback
        }
        return defaults.bool(forKey: key)
    }

    private func readDouble(forKey key: String, default fallback: Double) -> Double {
        guard defaults.object(forKey: key) != nil else {
            return fallback
        }
        return defaults.double(forKey: key)
    }

    private func readInt(forKey key: String, default fallback: Int) -> Int {
        guard defaults.object(forKey: key) != nil else {
            return fallback
        }
        return defaults.integer(forKey: key)
    }
}

/// Main-actor observable preferences store with immediate `UserDefaults` persistence and clamping.
@MainActor
@Observable
public final class AppPreferencesStore {
    public var appearanceMode: AppAppearanceMode {
        didSet {
            guard !isSynchronizing else { return }
            backing.setAppearanceMode(appearanceMode)
        }
    }

    public var keepAwakeDuringAgentRuns: Bool {
        didSet {
            guard !isSynchronizing else { return }
            backing.setKeepAwakeDuringAgentRuns(keepAwakeDuringAgentRuns)
        }
    }

    public var terminalFont: TerminalFontChoice {
        didSet {
            guard !isSynchronizing else { return }
            backing.setTerminalFont(terminalFont)
        }
    }

    public var terminalFontSize: Double {
        didSet {
            guard !isSynchronizing else { return }
            let clamped = backing.setTerminalFontSize(terminalFontSize)
            if clamped != terminalFontSize {
                withSynchronizing { terminalFontSize = clamped }
            }
        }
    }

    public var editorFont: EditorFontChoice {
        didSet {
            guard !isSynchronizing else { return }
            backing.setEditorFont(editorFont)
        }
    }

    public var editorFontSize: Double {
        didSet {
            guard !isSynchronizing else { return }
            let clamped = backing.setEditorFontSize(editorFontSize)
            if clamped != editorFontSize {
                withSynchronizing { editorFontSize = clamped }
            }
        }
    }

    public var defaultDevServerAllowLAN: Bool {
        didSet {
            guard !isSynchronizing else { return }
            backing.setDefaultDevServerAllowLAN(defaultDevServerAllowLAN)
        }
    }

    public var ompStatuslineEnabled: Bool {
        didSet {
            guard !isSynchronizing else { return }
            backing.setOmpStatuslineEnabled(ompStatuslineEnabled)
        }
    }

    public var ompShowThinkingBlocks: Bool {
        didSet {
            guard !isSynchronizing else { return }
            backing.setOmpShowThinkingBlocks(ompShowThinkingBlocks)
        }
    }

    public var ompSessionWarnCostUSD: Double {
        didSet {
            guard !isSynchronizing else { return }
            let clamped = backing.setOmpSessionWarnCostUSD(ompSessionWarnCostUSD)
            if clamped != ompSessionWarnCostUSD {
                withSynchronizing { ompSessionWarnCostUSD = clamped }
            }
        }
    }

    public var ompSessionMaxCostUSD: Double {
        didSet {
            guard !isSynchronizing else { return }
            let synced = backing.setOmpSessionMaxCostUSDWithWarnSync(ompSessionMaxCostUSD)
            if synced.maxCost != ompSessionMaxCostUSD || synced.warnCost != ompSessionWarnCostUSD {
                withSynchronizing {
                    ompSessionMaxCostUSD = synced.maxCost
                    ompSessionWarnCostUSD = synced.warnCost
                }
            }
        }
    }

    public var gitUserName: String {
        didSet {
            guard !isSynchronizing else { return }
            let sanitized = backing.setGitUserName(gitUserName)
            if sanitized != gitUserName {
                withSynchronizing { gitUserName = sanitized }
            }
        }
    }

    public var gitUserEmail: String {
        didSet {
            guard !isSynchronizing else { return }
            let sanitized = backing.setGitUserEmail(gitUserEmail)
            if sanitized != gitUserEmail {
                withSynchronizing { gitUserEmail = sanitized }
            }
        }
    }

    public var editorFormatter: EditorFormatterPreference {
        didSet {
            guard !isSynchronizing else { return }
            backing.setEditorFormatter(editorFormatter)
        }
    }

    public var editorFormatOnSave: Bool {
        didSet {
            guard !isSynchronizing else { return }
            backing.setEditorFormatOnSave(editorFormatOnSave)
        }
    }

    public var terminalOptionAsMetaKey: Bool {
        didSet {
            guard !isSynchronizing else { return }
            backing.setTerminalOptionAsMetaKey(terminalOptionAsMetaKey)
        }
    }

    public var editorCopilotEnabled: Bool {
        didSet {
            guard !isSynchronizing else { return }
            backing.setEditorCopilotEnabled(editorCopilotEnabled)
        }
    }

    public var editorCopilotModel: String {
        didSet {
            guard !isSynchronizing else { return }
            let sanitized = backing.setEditorCopilotModel(editorCopilotModel)
            if sanitized != editorCopilotModel {
                withSynchronizing { editorCopilotModel = sanitized }
            }
        }
    }

    public var editorCopilotDebounceMs: Int {
        didSet {
            guard !isSynchronizing else { return }
            let clamped = backing.setEditorCopilotDebounceMs(editorCopilotDebounceMs)
            if clamped != editorCopilotDebounceMs {
                withSynchronizing { editorCopilotDebounceMs = clamped }
            }
        }
    }

    public var editorCopilotBlockSensitiveFiles: Bool {
        didSet {
            guard !isSynchronizing else { return }
            backing.setEditorCopilotBlockSensitiveFiles(editorCopilotBlockSensitiveFiles)
        }
    }

    public var editorInlineAIProviderID: String {
        didSet {
            guard !isSynchronizing else { return }
            let sanitized = backing.setEditorInlineAIProviderID(editorInlineAIProviderID)
            if sanitized != editorInlineAIProviderID {
                withSynchronizing { editorInlineAIProviderID = sanitized }
            }
        }
    }

    public var cloudAIDataConsentGranted: Bool {
        didSet {
            guard !isSynchronizing else { return }
            backing.setCloudAIDataConsentGranted(cloudAIDataConsentGranted)
        }
    }

    public var consentedCloudAIHosts: [String] {
        didSet {
            guard !isSynchronizing else { return }
            let sanitized = backing.setConsentedCloudAIHosts(consentedCloudAIHosts)
            if sanitized != consentedCloudAIHosts {
                withSynchronizing { consentedCloudAIHosts = sanitized }
            }
        }
    }

    public var lastSelectedProviderID: String? {
        didSet {
            guard !isSynchronizing else { return }
            let sanitized = backing.setLastSelectedProviderID(lastSelectedProviderID)
            if sanitized != lastSelectedProviderID {
                withSynchronizing { lastSelectedProviderID = sanitized }
            }
        }
    }

    public var lastSelectedModelID: String? {
        didSet {
            guard !isSynchronizing else { return }
            let sanitized = backing.setLastSelectedModelID(lastSelectedModelID)
            if sanitized != lastSelectedModelID {
                withSynchronizing { lastSelectedModelID = sanitized }
            }
        }
    }

    public var rightSidebarWidthFraction: Double {
        didSet {
            guard !isSynchronizing else { return }
            let clamped = backing.setRightSidebarWidthFraction(rightSidebarWidthFraction)
            if clamped != rightSidebarWidthFraction {
                withSynchronizing { rightSidebarWidthFraction = clamped }
            }
        }
    }

    public var leftSidebarWidth: Double {
        didSet {
            guard !isSynchronizing else { return }
            let clamped = backing.setLeftSidebarWidth(leftSidebarWidth)
            if clamped != leftSidebarWidth {
                withSynchronizing { leftSidebarWidth = clamped }
            }
        }
    }

    @ObservationIgnored
    public nonisolated let backing: AppPreferencesBacking

    @ObservationIgnored
    private var isSynchronizing = false

    public init(backing: AppPreferencesBacking = AppPreferencesBacking()) {
        self.backing = backing
        let initial = backing.loadSnapshot()
        self.appearanceMode = initial.appearanceMode
        self.keepAwakeDuringAgentRuns = initial.keepAwakeDuringAgentRuns
        self.terminalFont = initial.terminalFont
        self.terminalFontSize = initial.terminalFontSize
        self.editorFont = initial.editorFont
        self.editorFontSize = initial.editorFontSize
        self.defaultDevServerAllowLAN = initial.defaultDevServerAllowLAN
        self.ompStatuslineEnabled = initial.ompStatuslineEnabled
        self.ompShowThinkingBlocks = initial.ompShowThinkingBlocks
        self.ompSessionWarnCostUSD = initial.ompSessionWarnCostUSD
        self.ompSessionMaxCostUSD = initial.ompSessionMaxCostUSD
        self.gitUserName = initial.gitUserName
        self.gitUserEmail = initial.gitUserEmail
        self.editorFormatter = initial.editorFormatter
        self.editorFormatOnSave = initial.editorFormatOnSave
        self.terminalOptionAsMetaKey = initial.terminalOptionAsMetaKey
        self.editorCopilotEnabled = initial.editorCopilotEnabled
        self.editorCopilotModel = initial.editorCopilotModel
        self.editorCopilotDebounceMs = initial.editorCopilotDebounceMs
        self.editorCopilotBlockSensitiveFiles = initial.editorCopilotBlockSensitiveFiles
        self.editorInlineAIProviderID = initial.editorInlineAIProviderID
        self.cloudAIDataConsentGranted = initial.cloudAIDataConsentGranted
        self.consentedCloudAIHosts = initial.consentedCloudAIHosts
        self.lastSelectedProviderID = backing.lastSelectedProviderID()
        self.lastSelectedModelID = backing.lastSelectedModelID()
        self.rightSidebarWidthFraction = backing.rightSidebarWidthFraction()
        self.leftSidebarWidth = backing.leftSidebarWidth()
    }

    public convenience init(defaults: UserDefaults) {
        self.init(backing: AppPreferencesBacking(defaults: defaults))
    }

    public func snapshot() -> AppSettingsSnapshot {
        AppSettingsSnapshot(
            appearanceMode: appearanceMode,
            keepAwakeDuringAgentRuns: keepAwakeDuringAgentRuns,
            terminalFont: terminalFont,
            terminalFontSize: terminalFontSize,
            editorFont: editorFont,
            editorFontSize: editorFontSize,
            defaultDevServerAllowLAN: defaultDevServerAllowLAN,
            ompStatuslineEnabled: ompStatuslineEnabled,
            ompShowThinkingBlocks: ompShowThinkingBlocks,
            ompSessionWarnCostUSD: ompSessionWarnCostUSD,
            ompSessionMaxCostUSD: ompSessionMaxCostUSD,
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

    public static func normalizedConsentHost(from rawURL: String) -> String? {
        AppPreferencesBacking.normalizedConsentHost(from: rawURL)
    }

    public func hasCloudAIConsent(forHost host: String) -> Bool {
        backing.hasCloudAIConsent(forHost: host)
    }

    public func hasCloudAIConsent(forProvider provider: LLMProviderConfig) -> Bool {
        backing.hasCloudAIConsent(forProvider: provider)
    }

    public func grantCloudAIConsent(forHost host: String) {
        backing.grantCloudAIConsent(forHost: host)
        let refreshed = backing.loadSnapshot()
        withSynchronizing {
            cloudAIDataConsentGranted = refreshed.cloudAIDataConsentGranted
            consentedCloudAIHosts = refreshed.consentedCloudAIHosts
        }
    }

    public func revokeAllCloudAIConsent() {
        backing.revokeAllCloudAIConsent()
        withSynchronizing {
            cloudAIDataConsentGranted = false
            consentedCloudAIHosts = []
        }
    }

    public func resetToDefaults() {
        let defaults = backing.resetToDefaults()
        withSynchronizing {
            appearanceMode = defaults.appearanceMode
            keepAwakeDuringAgentRuns = defaults.keepAwakeDuringAgentRuns
            terminalFont = defaults.terminalFont
            terminalFontSize = defaults.terminalFontSize
            editorFont = defaults.editorFont
            editorFontSize = defaults.editorFontSize
            defaultDevServerAllowLAN = defaults.defaultDevServerAllowLAN
            ompStatuslineEnabled = defaults.ompStatuslineEnabled
            ompShowThinkingBlocks = defaults.ompShowThinkingBlocks
            ompSessionWarnCostUSD = defaults.ompSessionWarnCostUSD
            ompSessionMaxCostUSD = defaults.ompSessionMaxCostUSD
            gitUserName = defaults.gitUserName
            gitUserEmail = defaults.gitUserEmail
            editorFormatter = defaults.editorFormatter
            editorFormatOnSave = defaults.editorFormatOnSave
            terminalOptionAsMetaKey = defaults.terminalOptionAsMetaKey
            editorCopilotEnabled = defaults.editorCopilotEnabled
            editorCopilotModel = defaults.editorCopilotModel
            editorCopilotDebounceMs = defaults.editorCopilotDebounceMs
            editorCopilotBlockSensitiveFiles = defaults.editorCopilotBlockSensitiveFiles
            editorInlineAIProviderID = defaults.editorInlineAIProviderID
            cloudAIDataConsentGranted = defaults.cloudAIDataConsentGranted
            consentedCloudAIHosts = defaults.consentedCloudAIHosts
            lastSelectedProviderID = nil
            lastSelectedModelID = nil
            rightSidebarWidthFraction = SplitPaneTreeEngine.defaultSidebarWidthFraction
            leftSidebarWidth = Double(SplitPaneTreeEngine.defaultLeftSidebarWidth)
        }
    }

    private func withSynchronizing(_ block: () -> Void) {
        isSynchronizing = true
        defer { isSynchronizing = false }
        block()
    }
}

/// Injects `-c user.name=...` and `-c user.email=...` into Git commit/rebase/pull/tag-creating CLI invocations
/// when neither `argv` nor the repository's `.git/config` already defines them.
public enum GitIdentityInjector {
    private static let identitySubcommands: Set<String> = [
        "commit",
        "merge",
        "cherry-pick",
        "revert",
        "rebase",
        "pull",
        "tag",
    ]

    private static let globalOptionsTakingSeparateValue: Set<String> = [
        "-c",
        "-C",
        "--git-dir",
        "--work-tree",
        "--namespace",
        "--super-prefix",
        "--config-env",
        "--exec-path",
    ]

    public static func injectIfNeeded(
        argv: [String],
        repoPath: String?,
        userName: String,
        userEmail: String
    ) -> [String] {
        let analysis = analyzeArgv(argv)
        guard let subcommand = analysis.subcommand,
              identitySubcommands.contains(subcommand)
        else {
            return argv
        }

        let cleanName = AppSettingsSnapshot.sanitizeGitIdentityValue(userName)
        let cleanEmail = AppSettingsSnapshot.sanitizeGitIdentityValue(userEmail)
        if cleanName.isEmpty && cleanEmail.isEmpty {
            return argv
        }

        let repoConfig = inspectRepoIdentityConfig(repoPath: repoPath)

        var prefix: [String] = []
        if !cleanName.isEmpty, !analysis.overridesUserName, !repoConfig.hasUserName {
            prefix.append(contentsOf: ["-c", "user.name=\(cleanName)"])
        }
        if !cleanEmail.isEmpty, !analysis.overridesUserEmail, !repoConfig.hasUserEmail {
            prefix.append(contentsOf: ["-c", "user.email=\(cleanEmail)"])
        }

        guard !prefix.isEmpty else {
            return argv
        }
        return prefix + argv
    }

    // MARK: - Helpers

    private struct ArgvAnalysis {
        var subcommand: String?
        var overridesUserName: Bool = false
        var overridesUserEmail: Bool = false
    }

    private static func analyzeArgv(_ argv: [String]) -> ArgvAnalysis {
        var analysis = ArgvAnalysis()
        var index = 0

        while index < argv.count {
            let arg = argv[index]
            if arg == "--" {
                break
            }

            if arg == "-c" {
                if index + 1 < argv.count {
                    recordConfigOverride(argv[index + 1], into: &analysis)
                    index += 2
                } else {
                    index += 1
                }
                continue
            }

            if arg.hasPrefix("-c") && arg.count > 2 {
                recordConfigOverride(String(arg.dropFirst(2)), into: &analysis)
                index += 1
                continue
            }

            if globalOptionsTakingSeparateValue.contains(arg) {
                index += (index + 1 < argv.count) ? 2 : 1
                continue
            }

            if arg.hasPrefix("-") {
                index += 1
                continue
            }

            analysis.subcommand = arg.lowercased()
            break
        }

        return analysis
    }

    private static func recordConfigOverride(_ assignment: String, into analysis: inout ArgvAnalysis) {
        guard let eqIndex = assignment.firstIndex(of: "=") else {
            return
        }
        let key = assignment[..<eqIndex]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if key == "user.name" {
            analysis.overridesUserName = true
        } else if key == "user.email" {
            analysis.overridesUserEmail = true
        }
    }

    private struct RepoIdentityConfig {
        var hasUserName: Bool = false
        var hasUserEmail: Bool = false
    }

    private static func inspectRepoIdentityConfig(repoPath: String?) -> RepoIdentityConfig {
        guard let repoPath = repoPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !repoPath.isEmpty
        else {
            return RepoIdentityConfig()
        }

        let fm = FileManager.default
        let repoURL = URL(fileURLWithPath: repoPath, isDirectory: true)
        let dotGitURL = repoURL.appendingPathComponent(".git", isDirectory: false)

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dotGitURL.path, isDirectory: &isDir) else {
            return RepoIdentityConfig()
        }

        var configURLs: [URL] = []
        if isDir.boolValue {
            configURLs.append(dotGitURL.appendingPathComponent("config", isDirectory: false))
        } else if let dotGitContents = try? String(contentsOf: dotGitURL, encoding: .utf8),
                  let gitDirURL = resolveGitDir(fromDotGitFileContents: dotGitContents, relativeTo: repoURL)
        {
            let commonDirFile = gitDirURL.appendingPathComponent("commondir", isDirectory: false)
            if let commonRaw = try? String(contentsOf: commonDirFile, encoding: .utf8) {
                let commonTrimmed = commonRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !commonTrimmed.isEmpty {
                    let commonURL = commonTrimmed.hasPrefix("/")
                        ? URL(fileURLWithPath: commonTrimmed, isDirectory: true).standardizedFileURL
                        : URL(fileURLWithPath: commonTrimmed, isDirectory: true, relativeTo: gitDirURL).standardizedFileURL
                    configURLs.append(commonURL.appendingPathComponent("config", isDirectory: false))
                }
            }
            configURLs.append(gitDirURL.appendingPathComponent("config", isDirectory: false))
            configURLs.append(gitDirURL.appendingPathComponent("config.worktree", isDirectory: false))
        }

        var result = RepoIdentityConfig()
        for configURL in configURLs {
            guard fm.fileExists(atPath: configURL.path),
                  let contents = try? String(contentsOf: configURL, encoding: .utf8)
            else {
                continue
            }
            let parsed = parseGitConfigIdentity(contents)
            if parsed.hasUserName { result.hasUserName = true }
            if parsed.hasUserEmail { result.hasUserEmail = true }
        }
        return result
    }

    private static func resolveGitDir(fromDotGitFileContents contents: String, relativeTo repoURL: URL) -> URL? {
        for rawLine in contents.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.lowercased().hasPrefix("gitdir:") else { continue }
            let rawPath = String(trimmed.dropFirst("gitdir:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawPath.isEmpty else { return nil }
            if rawPath.hasPrefix("/") {
                return URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL
            }
            return URL(fileURLWithPath: rawPath, isDirectory: true, relativeTo: repoURL).standardizedFileURL
        }
        return nil
    }

    private static func parseGitConfigIdentity(_ contents: String) -> RepoIdentityConfig {
        var result = RepoIdentityConfig()
        var inUserSection = false

        for rawLine in joinContinuedLines(contents) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") {
                continue
            }

            if trimmed.hasPrefix("["), let closeIdx = trimmed.firstIndex(of: "]") {
                let header = trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                inUserSection = (header == "user")
                continue
            }

            guard inUserSection, let eqIdx = trimmed.firstIndex(of: "=") else {
                continue
            }

            let key = trimmed[..<eqIdx]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard key == "name" || key == "email" else {
                continue
            }

            let rawValue = String(trimmed[trimmed.index(after: eqIdx)...])
            let value = stripCommentsAndQuotes(rawValue)
            if key == "name" {
                result.hasUserName = !value.isEmpty
            } else if key == "email" {
                result.hasUserEmail = !value.isEmpty
            }
        }

        return result
    }

    private static func stripCommentsAndQuotes(_ raw: String) -> String {
        var output = ""
        var inQuotes = false
        var escaped = false

        for ch in raw {
            if escaped {
                output.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                continue
            }
            if !inQuotes && (ch == "#" || ch == ";") {
                break
            }
            output.append(ch)
        }

        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func joinContinuedLines(_ contents: String) -> [String] {
        let normalized = contents.replacingOccurrences(of: "\r\n", with: "\n")
        let physicalLines = normalized.components(separatedBy: "\n")
        var logicalLines: [String] = []
        logicalLines.reserveCapacity(physicalLines.count)

        var buffer = ""
        var isContinuing = false

        for line in physicalLines {
            if isContinuing {
                buffer += line
            } else {
                buffer = line
            }

            let trimmed = buffer.trimmingCharacters(in: .whitespaces)
            let isComment = trimmed.hasPrefix("#") || trimmed.hasPrefix(";")
            if !isComment && hasOddTrailingBackslashes(buffer) {
                buffer.removeLast()
                isContinuing = true
            } else {
                logicalLines.append(buffer)
                buffer = ""
                isContinuing = false
            }
        }

        if isContinuing {
            logicalLines.append(buffer)
        }

        return logicalLines
    }

    private static func hasOddTrailingBackslashes(_ line: String) -> Bool {
        var count = 0
        for ch in line.reversed() {
            if ch == "\\" {
                count += 1
            } else {
                break
            }
        }
        return count % 2 == 1
    }
}
