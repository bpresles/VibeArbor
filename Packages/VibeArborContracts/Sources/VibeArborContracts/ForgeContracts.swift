import Foundation

/// Supported Git forge providers.
public enum ForgeKind: String, Codable, Sendable, CaseIterable {
    case github
    case gitlab
}

/// Authentication mechanism backing a `ForgeAccount`.
public enum ForgeAuthMethod: String, Codable, Sendable, CaseIterable {
    case oauthDeviceFlow
    case personalAccessToken
}

/// Authenticated GitHub or GitLab account metadata (secret token lives in Keychain under `keychainTag`).
public struct ForgeAccount: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let kind: ForgeKind
    public let hostURL: String
    public let username: String
    public let authMethod: ForgeAuthMethod
    public let keychainTag: String
    public let createdAt: Date

    public init(
        id: UUID,
        kind: ForgeKind,
        hostURL: String,
        username: String,
        authMethod: ForgeAuthMethod,
        keychainTag: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.hostURL = hostURL
        self.username = username
        self.authMethod = authMethod
        self.keychainTag = keychainTag
        self.createdAt = createdAt
    }
}

/// Remote Git repository returned by a forge API.
public struct ForgeRepository: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let fullName: String
    public let defaultBranch: String
    public let cloneURLHTTPS: String
    public let cloneURLSSH: String
    public let isPrivate: Bool

    public init(
        id: String,
        name: String,
        fullName: String,
        defaultBranch: String,
        cloneURLHTTPS: String,
        cloneURLSSH: String,
        isPrivate: Bool
    ) {
        self.id = id
        self.name = name
        self.fullName = fullName
        self.defaultBranch = defaultBranch
        self.cloneURLHTTPS = cloneURLHTTPS
        self.cloneURLSSH = cloneURLSSH
        self.isPrivate = isPrivate
    }
}

/// Pull request / merge request summary from GitHub or GitLab.
public struct ForgePullRequest: Codable, Sendable, Equatable, Identifiable {
    public let id: Int
    public let number: Int
    public let title: String
    public let author: String
    public let sourceBranch: String
    public let targetBranch: String
    public let state: String
    public let webURL: String
    public let isDraft: Bool

    public init(
        id: Int,
        number: Int,
        title: String,
        author: String,
        sourceBranch: String,
        targetBranch: String,
        state: String,
        webURL: String,
        isDraft: Bool
    ) {
        self.id = id
        self.number = number
        self.title = title
        self.author = author
        self.sourceBranch = sourceBranch
        self.targetBranch = targetBranch
        self.state = state
        self.webURL = webURL
        self.isDraft = isDraft
    }
}

/// GitHub OAuth 2.0 Device Authorization Grant response payload.
public struct GitHubDeviceCodeResponse: Codable, Sendable, Equatable {
    public let deviceCode: String
    public let userCode: String
    public let verificationURI: String
    public let expiresIn: Int
    public let interval: Int

    public init(
        deviceCode: String,
        userCode: String,
        verificationURI: String,
        expiresIn: Int,
        interval: Int
    ) {
        self.deviceCode = deviceCode
        self.userCode = userCode
        self.verificationURI = verificationURI
        self.expiresIn = expiresIn
        self.interval = interval
    }

    enum CodingKeys: String, CodingKey {
        case deviceCode = "device_code"
        case userCode = "user_code"
        case verificationURI = "verification_uri"
        case expiresIn = "expires_in"
        case interval
    }
}
