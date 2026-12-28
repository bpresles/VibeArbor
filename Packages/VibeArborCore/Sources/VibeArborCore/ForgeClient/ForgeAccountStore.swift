import Foundation
import VibeArborContracts

/// Persists connected `ForgeAccount` metadata in `VibeArborInternal.noindex/db/forge-accounts.json`
/// while storing secret OAuth tokens and PATs strictly in `KeychainStoring`.
public final class ForgeAccountStore: @unchecked Sendable {
    public static let tokenTagPrefix = "forge.token."

    private let keychain: KeychainStoring
    private let metadataFileURL: URL
    private let lock = NSLock()

    public init(
        keychain: KeychainStoring = SecurityKeychainStore(),
        appGroupContainer: AppGroupContainer = AppGroupContainer()
    ) {
        self.keychain = keychain
        self.metadataFileURL = appGroupContainer.layoutURLs().db
            .appendingPathComponent("forge-accounts.json", isDirectory: false)
    }

    public init(
        keychain: KeychainStoring,
        metadataFileURL: URL
    ) {
        self.keychain = keychain
        self.metadataFileURL = metadataFileURL
    }

    public func saveAccount(
        kind: ForgeKind,
        hostURL: String,
        username: String,
        authMethod: ForgeAuthMethod,
        token: String,
        requireBiometrics: Bool = false
    ) throws -> ForgeAccount {
        let id = UUID()
        let tag = "\(Self.tokenTagPrefix)\(id.uuidString)"

        lock.lock()
        defer { lock.unlock() }

        try keychain.setData(Data(token.utf8), forTag: tag, requireBiometrics: requireBiometrics)

        let account = ForgeAccount(
            id: id,
            kind: kind,
            hostURL: hostURL,
            username: username,
            authMethod: authMethod,
            keychainTag: tag
        )

        var existing = try loadMetadataUnlocked()
        existing.append(account)
        do {
            try saveMetadataUnlocked(existing)
        } catch {
            try? keychain.deleteData(forTag: tag)
            throw error
        }
        return account
    }

    public func listAccounts() throws -> [ForgeAccount] {
        lock.lock()
        defer { lock.unlock() }
        return try loadMetadataUnlocked()
    }

    public func loadToken(for account: ForgeAccount) throws -> String? {
        guard let data = try keychain.getData(forTag: account.keychainTag) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public func deleteAccount(id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }

        var existing = try loadMetadataUnlocked()
        guard let index = existing.firstIndex(where: { $0.id == id }) else {
            return
        }
        let removed = existing.remove(at: index)
        try keychain.deleteData(forTag: removed.keychainTag)
        try saveMetadataUnlocked(existing)
    }

    private func loadMetadataUnlocked() throws -> [ForgeAccount] {
        guard FileManager.default.fileExists(atPath: metadataFileURL.path) else {
            return []
        }
        let data = try Data(contentsOf: metadataFileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([ForgeAccount].self, from: data)
    }

    private func saveMetadataUnlocked(_ accounts: [ForgeAccount]) throws {
        let directory = metadataFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(accounts)
        try data.write(to: metadataFileURL, options: .atomic)
    }
}
