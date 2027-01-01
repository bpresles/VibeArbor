import Foundation
import VibeArborContracts

/// Persists non-secret `GitHubCopilotAccountMetadata` in `VibeArborInternal.noindex/db/copilot-account.json`
/// while storing the GitHub OAuth token strictly in `KeychainStoring` (device-only, non-biometric).
public final class GitHubCopilotAuthStore: @unchecked Sendable {
    public static let defaultOAuthClientID = "Iv1.b507a08c87ecfe98"
    public static let defaultScope = "read:user"
    public static let defaultHostURL = "https://github.com"
    public static let oauthTokenKeychainTag = "copilot.oauth.token"

    private let keychain: KeychainStoring
    private let metadataFileURL: URL
    private let lock = NSLock()

    public init(
        keychain: KeychainStoring = SecurityKeychainStore(),
        appGroupContainer: AppGroupContainer = AppGroupContainer()
    ) {
        self.keychain = keychain
        self.metadataFileURL = appGroupContainer.layoutURLs().db
            .appendingPathComponent("copilot-account.json", isDirectory: false)
    }

    public init(
        keychain: KeychainStoring,
        metadataFileURL: URL
    ) {
        self.keychain = keychain
        self.metadataFileURL = metadataFileURL
    }

    /// Saves the OAuth token to Keychain (`requireBiometrics: false`) and writes account metadata atomically.
    /// Rolls back the Keychain entry if writing metadata fails.
    public func saveAccount(metadata: GitHubCopilotAccountMetadata, oauthToken: String) throws {
        lock.lock()
        defer { lock.unlock() }

        try keychain.setData(
            Data(oauthToken.utf8),
            forTag: Self.oauthTokenKeychainTag,
            requireBiometrics: false
        )

        do {
            try saveMetadataUnlocked(metadata)
        } catch {
            try? keychain.deleteData(forTag: Self.oauthTokenKeychainTag)
            throw error
        }
    }

    public func loadAccount() throws -> GitHubCopilotAccountMetadata? {
        lock.lock()
        defer { lock.unlock() }
        return try loadMetadataUnlocked()
    }

    public func loadOAuthToken() throws -> String? {
        lock.lock()
        defer { lock.unlock() }

        guard let data = try keychain.getData(forTag: Self.oauthTokenKeychainTag) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public func updateMetadata(_ metadata: GitHubCopilotAccountMetadata) throws {
        lock.lock()
        defer { lock.unlock() }
        try saveMetadataUnlocked(metadata)
    }

    public func clearAccount() throws {
        lock.lock()
        defer { lock.unlock() }

        try keychain.deleteData(forTag: Self.oauthTokenKeychainTag)
        if FileManager.default.fileExists(atPath: metadataFileURL.path) {
            try FileManager.default.removeItem(at: metadataFileURL)
        }
    }

    /// Validates that `raw` is a strict `https://` origin URL with non-empty host
    /// and no userinfo, query, or fragment.
    public static func normalizeAndValidateHostURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CopilotAuthError.invalidHostURL(raw)
        }

        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              !scheme.isEmpty
        else {
            throw CopilotAuthError.invalidHostURL(raw)
        }

        if scheme == "http" {
            throw CopilotAuthError.insecureEndpoint("Plaintext http:// is not allowed for GitHub Copilot host URLs.")
        }
        guard scheme == "https" else {
            throw CopilotAuthError.invalidHostURL(raw)
        }

        guard components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil
        else {
            throw CopilotAuthError.invalidHostURL(raw)
        }

        guard let host = components.host?.lowercased(), !host.isEmpty else {
            throw CopilotAuthError.invalidHostURL(raw)
        }

        components.scheme = "https"
        components.host = host
        components.path = ""
        guard let normalized = components.url else {
            throw CopilotAuthError.invalidHostURL(raw)
        }
        return normalized
    }

    /// Resolves the GitHub REST API base URL for `hostURL`.
    public static func apiBaseURL(forHost hostURL: URL) -> URL {
        if hostURL.host?.lowercased() == "github.com" {
            return URL(string: "https://api.github.com")!
        }
        return hostURL.appendingPathComponent("api/v3")
    }

    // MARK: - Private

    private func loadMetadataUnlocked() throws -> GitHubCopilotAccountMetadata? {
        guard FileManager.default.fileExists(atPath: metadataFileURL.path) else {
            return nil
        }
        let data = try Data(contentsOf: metadataFileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(GitHubCopilotAccountMetadata.self, from: data)
    }

    private func saveMetadataUnlocked(_ metadata: GitHubCopilotAccountMetadata) throws {
        let directory = metadataFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(metadata)
        try data.write(to: metadataFileURL, options: .atomic)
    }
}
