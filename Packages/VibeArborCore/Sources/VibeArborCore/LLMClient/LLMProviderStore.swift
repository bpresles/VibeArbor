import Foundation
import VibeArborContracts

/// Persists Cloud BYOK & LAN/Tailscale LLM provider configs in `VibeArborInternal.noindex/db/llm-providers.json`
/// while storing secret API keys strictly in device-only `KeychainStoring`.
public final class LLMProviderStore: @unchecked Sendable {
    public static let keyTagPrefix = "app.vibearbor.llm."

    public enum StoreError: Error, LocalizedError, Sendable, Equatable {
        case invalidEndpointURL(String)
        case insecureEndpoint(String)
        case emptyDisplayName

        public var errorDescription: String? {
            switch self {
            case let .invalidEndpointURL(raw):
                return "Invalid LLM provider endpoint URL: '\(raw)'."
            case let .insecureEndpoint(message):
                return message
            case .emptyDisplayName:
                return "Provider display name cannot be empty."
            }
        }
    }

    private let keychain: KeychainStoring
    private let metadataFileURL: URL
    private let lock = NSLock()

    public init(
        keychain: KeychainStoring = SecurityKeychainStore(),
        appGroupContainer: AppGroupContainer = AppGroupContainer()
    ) {
        self.keychain = keychain
        self.metadataFileURL = appGroupContainer.layoutURLs().db
            .appendingPathComponent("llm-providers.json", isDirectory: false)
    }

    public init(
        keychain: KeychainStoring,
        metadataFileURL: URL
    ) {
        self.keychain = keychain
        self.metadataFileURL = metadataFileURL
    }

    /// Validates that cloud and Tailscale endpoints strictly use `https://`, while `http://` is allowed ONLY
    /// when `isLANEndpoint && allowPlaintextLAN` and host is permitted by iOS `NSAllowsLocalNetworking`
    /// (loopback, `.local`, or RFC 1918 private IPv4 — never Tailscale CGNAT `100.64.0.0/10`).
    public static func validateEndpointURL(
        _ rawURL: String,
        isLANEndpoint: Bool,
        allowPlaintextLAN: Bool
    ) throws -> URL {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              components.user == nil && components.password == nil,
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            throw StoreError.invalidEndpointURL(rawURL)
        }

        if scheme == "https" {
            guard let url = components.url else {
                throw StoreError.invalidEndpointURL(rawURL)
            }
            return url
        }

        guard scheme == "http" else {
            throw StoreError.invalidEndpointURL(rawURL)
        }

        if isTailscaleCGNATHost(host) {
            throw StoreError.insecureEndpoint(
                "iOS App Transport Security (ATS) blocks plaintext HTTP to Tailscale CGNAT IPs (100.64.0.0/10). Enable HTTPS with 'tailscale serve' and use https://<host>.ts.net instead (no ATS exception needed)."
            )
        }

        guard isLANEndpoint, allowPlaintextLAN, isPermittedLocalLANHost(host) else {
            throw StoreError.insecureEndpoint(
                "Plaintext HTTP is blocked for '\(host)'. Cloud providers and Tailscale endpoints require https://; http:// is permitted only for loopback, RFC 1918 LAN, or .local hosts with explicit opt-in."
            )
        }

        guard let url = components.url else {
            throw StoreError.invalidEndpointURL(rawURL)
        }
        return url
    }

    /// Returns `true` for Tailscale CGNAT IPv4 addresses (`100.64.0.0/10`).
    public static func isTailscaleCGNATHost(_ host: String) -> Bool {
        guard let octets = parseIPv4Octets(host) else {
            return false
        }
        return octets[0] == 100 && (64...127).contains(octets[1])
    }

    /// Returns `true` for Tailscale MagicDNS HTTPS hostnames (`*.ts.net`).
    public static func isTailscaleHTTPSHost(_ host: String) -> Bool {
        let lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.count > 7 && lower.hasSuffix(".ts.net")
    }

    /// Returns `true` for local LAN hosts permitted by iOS `NSAllowsLocalNetworking`:
    /// loopback (`localhost`, `127.0.0.1`, `::1`), `.local` Bonjour hosts, and RFC 1918 private IPv4
    /// (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`). Excludes Tailscale CGNAT (`100.64.0.0/10`).
    public static func isPermittedLocalLANHost(_ host: String) -> Bool {
        let lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "localhost" || lower == "127.0.0.1" || lower == "::1" || lower == "[::1]" {
            return true
        }
        if lower.count > 6 && lower.hasSuffix(".local") {
            return true
        }

        guard let octets = parseIPv4Octets(lower) else {
            return false
        }

        // RFC 1918: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16
        if octets[0] == 10 { return true }
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
        if octets[0] == 192 && octets[1] == 168 { return true }

        return false
    }

    /// Legacy symbol retained for source compatibility; delegates to `isPermittedLocalLANHost(_:)`
    /// (loopback, `.local`, and RFC 1918 private IPv4 only — Tailscale CGNAT `100.64.0.0/10` is excluded).
    public static func isPermittedLANOrTailscaleHost(_ host: String) -> Bool {
        isPermittedLocalLANHost(host)
    }

    private static func parseIPv4Octets(_ host: String) -> [Int]? {
        let lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = lower.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else {
            return nil
        }

        var octets: [Int] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = Int(part),
                  (0...255).contains(value)
            else {
                return nil
            }
            octets.append(value)
        }
        return octets
    }

    public func listProviders() throws -> [LLMProviderConfig] {
        try lock.withLock {
            try loadMetadataUnlocked()
        }
    }

    @discardableResult
    public func saveProvider(
        _ config: LLMProviderConfig,
        apiKey: String?,
        requireBiometrics: Bool = false
    ) throws -> LLMProviderConfig {
        let name = config.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw StoreError.emptyDisplayName
        }
        let model = config.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)

        let validatedURL = try Self.validateEndpointURL(
            config.baseURL,
            isLANEndpoint: config.isLANEndpoint,
            allowPlaintextLAN: config.allowPlaintextLAN
        )

        let resolvedTag = config.keychainTag.isEmpty
            ? "\(Self.keyTagPrefix)\(config.id.uuidString)"
            : config.keychainTag

        let normalized = LLMProviderConfig(
            id: config.id,
            kind: config.kind,
            displayName: name,
            baseURL: validatedURL.absoluteString,
            defaultModel: model,
            isLANEndpoint: config.isLANEndpoint,
            keychainTag: resolvedTag,
            allowPlaintextLAN: config.allowPlaintextLAN
        )

        try lock.withLock {
            if let apiKey {
                let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedKey.isEmpty {
                    try keychain.deleteData(forTag: resolvedTag)
                } else {
                    try keychain.setData(Data(trimmedKey.utf8), forTag: resolvedTag, requireBiometrics: requireBiometrics)
                }
            }

            var providers = try loadMetadataUnlocked()
            if let existingIndex = providers.firstIndex(where: { $0.id == normalized.id }) {
                providers[existingIndex] = normalized
            } else {
                providers.append(normalized)
            }
            try saveMetadataUnlocked(providers)
        }

        return normalized
    }

    public func hasStoredAPIKey(for provider: LLMProviderConfig) -> Bool {
        guard !provider.keychainTag.isEmpty else {
            return false
        }
        return (try? keychain.listTags(prefix: provider.keychainTag))?.contains(provider.keychainTag) ?? false
    }

    public func loadAPIKey(for provider: LLMProviderConfig) throws -> String? {
        guard let data = try keychain.getData(forTag: provider.keychainTag) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public func loadAPIKeyNonInteractive(for provider: LLMProviderConfig) throws -> String? {
        guard let data = try keychain.getDataNonInteractive(forTag: provider.keychainTag) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public func deleteProvider(id: UUID) throws {
        try lock.withLock {
            var providers = try loadMetadataUnlocked()
            guard let index = providers.firstIndex(where: { $0.id == id }) else {
                return
            }
            let removed = providers.remove(at: index)
            try keychain.deleteData(forTag: removed.keychainTag)
            try saveMetadataUnlocked(providers)
        }
    }

    /// Reorders persisted providers in `llm-providers.json` according to `orderedIDs`,
    /// appending any existing providers not listed in `orderedIDs` in their original order,
    /// while leaving all Keychain API keys untouched.
    @discardableResult
    public func reorderProviders(orderedIDs: [UUID]) throws -> [LLMProviderConfig] {
        try lock.withLock {
            let providers = try loadMetadataUnlocked()
            var byID: [UUID: LLMProviderConfig] = [:]
            byID.reserveCapacity(providers.count)
            for provider in providers {
                byID[provider.id] = provider
            }

            var reordered: [LLMProviderConfig] = []
            reordered.reserveCapacity(providers.count)
            var placed = Set<UUID>()

            for id in orderedIDs where !placed.contains(id) {
                if let match = byID[id] {
                    reordered.append(match)
                    placed.insert(id)
                }
            }

            for provider in providers where !placed.contains(provider.id) {
                reordered.append(provider)
                placed.insert(provider.id)
            }

            try saveMetadataUnlocked(reordered)
            return reordered
        }
    }

    // MARK: - Persistence

    private func loadMetadataUnlocked() throws -> [LLMProviderConfig] {
        guard FileManager.default.fileExists(atPath: metadataFileURL.path) else {
            return []
        }
        let data = try Data(contentsOf: metadataFileURL)
        return try JSONDecoder().decode([LLMProviderConfig].self, from: data)
    }

    private func saveMetadataUnlocked(_ providers: [LLMProviderConfig]) throws {
        let directory = metadataFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(providers)
        try data.write(to: metadataFileURL, options: .atomic)
    }
}
