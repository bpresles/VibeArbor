import CryptoKit
import Foundation
import Security
import VibeArborContracts

/// Generates, formats, fingerprints, and manages SSH keypairs with private keys stored strictly in `KeychainStoring`.
public final class SSHKeyManager: @unchecked Sendable {
    public static let privateKeyTagPrefix = "ssh.privkey."

    public enum SSHKeyError: Error, LocalizedError, Sendable, Equatable {
        case emptyLabel
        case keyNotFound(UUID)

        public var errorDescription: String? {
            switch self {
            case .emptyLabel:
                return "SSH key label must not be empty."
            case let .keyNotFound(id):
                return "SSH key \(id.uuidString) was not found."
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
            .appendingPathComponent("ssh-keys.json", isDirectory: false)
    }

    public init(
        keychain: KeychainStoring,
        metadataFileURL: URL
    ) {
        self.keychain = keychain
        self.metadataFileURL = metadataFileURL
    }

    /// Generates a new SSH keypair, stores the private key PEM strictly in `keychain`,
    /// and persists non-secret metadata in `metadataFileURL`.
    public func generateKey(
        label: String,
        algorithm: SSHKeyAlgorithm,
        requireBiometrics: Bool = false
    ) throws -> SSHKeyMetadata {
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLabel.isEmpty else {
            throw SSHKeyError.emptyLabel
        }
        let comment = trimmedLabel.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")

        let id = UUID()
        let tag = "\(Self.privateKeyTagPrefix)\(id.uuidString)"
        let encoded = Self.generateKeyMaterial(algorithm: algorithm, comment: comment)

        lock.lock()
        defer { lock.unlock() }

        // Private key is written strictly to Keychain, never to disk.
        try keychain.setData(Data(encoded.privateKeyPEM.utf8), forTag: tag, requireBiometrics: requireBiometrics)

        let metadata = SSHKeyMetadata(
            id: id,
            label: comment,
            algorithm: algorithm,
            publicKeyOpenSSH: encoded.publicKeyOpenSSH,
            fingerprintSHA256: encoded.fingerprintSHA256,
            keychainTag: tag,
            requireBiometrics: requireBiometrics
        )

        var existing = try loadMetadataUnlocked()
        existing.append(metadata)
        do {
            try saveMetadataUnlocked(existing)
        } catch {
            try? keychain.deleteData(forTag: tag)
            throw error
        }

        return metadata
    }

    /// Lists all persisted SSH key metadata records (never exposes private keys).
    public func listKeys() throws -> [SSHKeyMetadata] {
        lock.lock()
        defer { lock.unlock() }
        return try loadMetadataUnlocked()
    }

    /// Deletes both the Keychain-stored private key and the persisted metadata record.
    public func deleteKey(id: UUID) throws {
        lock.lock()
        defer { lock.unlock() }

        var existing = try loadMetadataUnlocked()
        guard let index = existing.firstIndex(where: { $0.id == id }) else {
            throw SSHKeyError.keyNotFound(id)
        }

        let target = existing.remove(at: index)
        try keychain.deleteData(forTag: target.keychainTag)
        try saveMetadataUnlocked(existing)
    }

    /// Loads the private key PEM string for `id` directly from `KeychainStoring`.
    public func loadPrivateKeyPEM(for id: UUID) throws -> String? {
        lock.lock()
        let existing = try loadMetadataUnlocked()
        lock.unlock()

        guard let metadata = existing.first(where: { $0.id == id }) else {
            return nil
        }
        return try loadPrivateKeyPEM(keychainTag: metadata.keychainTag)
    }

    /// Loads the private key PEM string for a known Keychain tag directly from `KeychainStoring`.
    public func loadPrivateKeyPEM(keychainTag: String) throws -> String? {
        guard let data = try keychain.getData(forTag: keychainTag) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - OpenSSH Wire Encoding & Fingerprints

    private struct EncodedKeyMaterial {
        let publicKeyOpenSSH: String
        let fingerprintSHA256: String
        let privateKeyPEM: String
    }

    private static func generateKeyMaterial(
        algorithm: SSHKeyAlgorithm,
        comment: String
    ) -> EncodedKeyMaterial {
        switch algorithm {
        case .ed25519:
            let privateKey = Curve25519.Signing.PrivateKey()
            let publicRaw = privateKey.publicKey.rawRepresentation
            let seedRaw = privateKey.rawRepresentation

            var wire = Data()
            appendSSHString("ssh-ed25519", to: &wire)
            appendSSHString(publicRaw, to: &wire)

            let publicLine = "ssh-ed25519 \(wire.base64EncodedString()) \(comment)"
            let fingerprint = sha256Fingerprint(of: wire)
            let pem = encodeOpenSSHEd25519PrivateKeyPEM(
                publicWireBlob: wire,
                publicKeyRaw: publicRaw,
                privateSeedRaw: seedRaw,
                comment: comment
            )
            return EncodedKeyMaterial(
                publicKeyOpenSSH: publicLine,
                fingerprintSHA256: fingerprint,
                privateKeyPEM: pem
            )

        case .ecdsaP256:
            let privateKey = P256.Signing.PrivateKey()
            let pointX963 = privateKey.publicKey.x963Representation

            var wire = Data()
            appendSSHString("ecdsa-sha2-nistp256", to: &wire)
            appendSSHString("nistp256", to: &wire)
            appendSSHString(pointX963, to: &wire)

            let publicLine = "ecdsa-sha2-nistp256 \(wire.base64EncodedString()) \(comment)"
            let fingerprint = sha256Fingerprint(of: wire)
            let pem = privateKey.pemRepresentation
            return EncodedKeyMaterial(
                publicKeyOpenSSH: publicLine,
                fingerprintSHA256: fingerprint,
                privateKeyPEM: pem
            )
        }
    }

    /// Computes OpenSSH `SHA256:<unpadded-base64>` fingerprint over the RFC 4251 public key wire blob.
    public static func sha256Fingerprint(of wireBlob: Data) -> String {
        let digest = SHA256.hash(data: wireBlob)
        let unpadded = Data(digest)
            .base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        return "SHA256:\(unpadded)"
    }

    /// Encodes an Ed25519 private key in OpenSSH `openssh-key-v1` PEM format.
    private static func encodeOpenSSHEd25519PrivateKeyPEM(
        publicWireBlob: Data,
        publicKeyRaw: Data,
        privateSeedRaw: Data,
        comment: String
    ) -> String {
        let checkInt = UInt32.random(in: 0...UInt32.max)
        var privateSection = Data()
        appendUInt32(checkInt, to: &privateSection)
        appendUInt32(checkInt, to: &privateSection)
        appendSSHString("ssh-ed25519", to: &privateSection)
        appendSSHString(publicKeyRaw, to: &privateSection)

        // OpenSSH ssh-ed25519 private payload is 64 bytes: 32-byte seed || 32-byte public key.
        var combinedSecret = Data(capacity: privateSeedRaw.count + publicKeyRaw.count)
        combinedSecret.append(privateSeedRaw)
        combinedSecret.append(publicKeyRaw)
        appendSSHString(combinedSecret, to: &privateSection)
        appendSSHString(comment, to: &privateSection)

        // Deterministic OpenSSH padding bytes (1, 2, 3, ...) to 8-byte cipher block boundary.
        let remainder = privateSection.count % 8
        if remainder != 0 {
            let paddingNeeded = 8 - remainder
            for padByte in 1...paddingNeeded {
                privateSection.append(UInt8(padByte))
            }
        }

        var envelope = Data("openssh-key-v1\0".utf8)
        appendSSHString("none", to: &envelope) // ciphername
        appendSSHString("none", to: &envelope) // kdfname
        appendSSHString(Data(), to: &envelope) // kdfoptions
        appendUInt32(1, to: &envelope) // number of keys
        appendSSHString(publicWireBlob, to: &envelope)
        appendSSHString(privateSection, to: &envelope)

        let wrapped = wrapBase64(envelope.base64EncodedString(), lineLength: 70)
        return "-----BEGIN OPENSSH PRIVATE KEY-----\n\(wrapped)\n-----END OPENSSH PRIVATE KEY-----\n"
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { bytes in
            data.append(contentsOf: bytes)
        }
    }

    private static func appendSSHString(_ value: String, to data: inout Data) {
        appendSSHString(Data(value.utf8), to: &data)
    }

    private static func appendSSHString(_ value: Data, to data: inout Data) {
        appendUInt32(UInt32(value.count), to: &data)
        data.append(value)
    }

    private static func wrapBase64(_ encoded: String, lineLength: Int) -> String {
        var lines: [Substring] = []
        var index = encoded.startIndex
        while index < encoded.endIndex {
            let nextIndex = encoded.index(index, offsetBy: lineLength, limitedBy: encoded.endIndex) ?? encoded.endIndex
            lines.append(encoded[index..<nextIndex])
            index = nextIndex
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Metadata Persistence

    private func loadMetadataUnlocked() throws -> [SSHKeyMetadata] {
        guard FileManager.default.fileExists(atPath: metadataFileURL.path) else {
            return []
        }
        let data = try Data(contentsOf: metadataFileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([SSHKeyMetadata].self, from: data)
    }

    private func saveMetadataUnlocked(_ metadata: [SSHKeyMetadata]) throws {
        let directory = metadataFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(metadata)
        try data.write(to: metadataFileURL, options: .atomic)
    }
}
