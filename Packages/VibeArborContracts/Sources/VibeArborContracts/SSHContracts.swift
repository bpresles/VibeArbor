import Foundation

/// Supported SSH asymmetric key algorithms stored in the local iPadOS Keychain (`ThisDeviceOnly`).
public enum SSHKeyAlgorithm: String, Codable, Sendable, CaseIterable {
    case ed25519
    case ecdsaP256
}

/// Non-secret metadata for a user SSH keypair managed by `SecretsVault`.
public struct SSHKeyMetadata: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let label: String
    public let algorithm: SSHKeyAlgorithm
    public let publicKeyOpenSSH: String
    public let fingerprintSHA256: String
    public let keychainTag: String
    public let requireBiometrics: Bool
    public let createdAt: Date

    public init(
        id: UUID,
        label: String,
        algorithm: SSHKeyAlgorithm,
        publicKeyOpenSSH: String,
        fingerprintSHA256: String,
        keychainTag: String,
        requireBiometrics: Bool,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.label = label
        self.algorithm = algorithm
        self.publicKeyOpenSSH = publicKeyOpenSSH
        self.fingerprintSHA256 = fingerprintSHA256
        self.keychainTag = keychainTag
        self.requireBiometrics = requireBiometrics
        self.createdAt = createdAt
    }
}
