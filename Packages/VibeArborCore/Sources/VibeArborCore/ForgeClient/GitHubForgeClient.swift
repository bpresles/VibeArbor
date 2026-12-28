import Foundation
import VibeArborContracts

/// GitHub REST + OAuth 2.0 Device Flow client.
public struct GitHubForgeClient: Sendable {
    public static let defaultAPIBaseURL = URL(string: "https://api.github.com")!
    public static let defaultOAuthBaseURL = URL(string: "https://github.com")!

    private let transport: HTTPTransport
    private let apiBaseURL: URL
    private let oauthBaseURL: URL

    public init(
        transport: HTTPTransport = URLSessionHTTPTransport(),
        apiBaseURL: URL = GitHubForgeClient.defaultAPIBaseURL,
        oauthBaseURL: URL = GitHubForgeClient.defaultOAuthBaseURL
    ) {
        self.transport = transport
        self.apiBaseURL = apiBaseURL
        self.oauthBaseURL = oauthBaseURL
    }

    // MARK: - OAuth 2.0 Device Flow

    /// Initiates RFC 8628 GitHub OAuth Device Authorization Grant (`POST /login/device/code`).
    public func startDeviceFlow(
        clientID: String,
        scope: String = "repo read:user"
    ) async throws -> GitHubDeviceCodeResponse {
        let endpoint = oauthBaseURL.appendingPathComponent("login/device/code")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try ForgeJSONCoding.encode([
            "client_id": clientID,
            "scope": scope,
        ])

        let (data, response) = try await transport.send(request)
        guard response.isSuccessStatusCode else {
            throw ForgeError.httpError(
                statusCode: response.statusCode,
                message: ForgeJSONCoding.extractErrorMessage(from: data)
            )
        }
        return try ForgeJSONCoding.decode(GitHubDeviceCodeResponse.self, from: data)
    }

    /// Polls `/login/oauth/access_token` handling `authorization_pending`, `slow_down`, `expired_token`, and `access_denied`.
    public func pollDeviceFlowToken(
        clientID: String,
        deviceCode: String,
        intervalSeconds: Int = 5,
        maxAttempts: Int = 60,
        sleepHandler: (@Sendable (Duration) async throws -> Void)? = nil
    ) async throws -> String {
        let sleeper: @Sendable (Duration) async throws -> Void = sleepHandler ?? { duration in
            try await Task.sleep(for: duration)
        }
        var currentInterval = max(1, intervalSeconds)
        let endpoint = oauthBaseURL.appendingPathComponent("login/oauth/access_token")

        for attempt in 0..<max(1, maxAttempts) {
            if attempt > 0 {
                try await sleeper(.seconds(currentInterval))
            }

            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try ForgeJSONCoding.encode([
                "client_id": clientID,
                "device_code": deviceCode,
                "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
            ])

            let (data, response) = try await transport.send(request)
            // RFC 8628 §3.5: OAuth token endpoint may return polling errors with HTTP 400 or HTTP 200.
            let tokenPayload = try? JSONDecoder().decode(DeviceTokenPayload.self, from: data)
            if response.isSuccessStatusCode {
                guard let tokenPayload else {
                    throw ForgeError.decodingError("Invalid JSON in GitHub Device Flow response.")
                }
                if let accessToken = tokenPayload.accessToken, !accessToken.isEmpty {
                    return accessToken
                }
            } else if response.statusCode == 400, let tokenPayload, tokenPayload.error != nil {
                // Fall through to RFC 8628 error switch below.
            } else {
                throw ForgeError.httpError(
                    statusCode: response.statusCode,
                    message: ForgeJSONCoding.extractErrorMessage(from: data)
                )
            }

            switch tokenPayload?.error {
            case "authorization_pending":
                continue
            case "slow_down":
                // RFC 8628 section 3.5: increase polling interval by 5 seconds.
                currentInterval += 5
                continue
            case "expired_token", "access_denied":
                throw ForgeError.oauthError(
                    code: tokenPayload?.error ?? "unknown",
                    description: tokenPayload?.errorDescription
                )
            case let .some(otherError):
                throw ForgeError.oauthError(code: otherError, description: tokenPayload?.errorDescription)
            case .none:
                throw ForgeError.decodingError("Missing access_token and error in GitHub OAuth response.")
            }
        }

        throw ForgeError.oauthTimedOut
    }

    // MARK: - Authenticated REST API

    public func validatePAT(_ token: String) async throws -> String {
        try await fetchUser(token: token)
    }

    public func fetchUser(token: String) async throws -> String {
        let request = authorizedRequest(path: "user", method: "GET", token: token)
        let (data, response) = try await transport.send(request)
        try ensureSuccess(response: response, data: data)
        let payload = try ForgeJSONCoding.decode(GitHubUserPayload.self, from: data)
        return payload.login
    }

    public func listRepositories(
        token: String,
        page: Int = 1,
        perPage: Int = 50
    ) async throws -> [ForgeRepository] {
        let query = [
            URLQueryItem(name: "sort", value: "updated"),
            URLQueryItem(name: "page", value: "\(page)"),
            URLQueryItem(name: "per_page", value: "\(perPage)"),
        ]
        let request = authorizedRequest(path: "user/repos", method: "GET", token: token, queryItems: query)
        let (data, response) = try await transport.send(request)
        try ensureSuccess(response: response, data: data)
        let payloads = try ForgeJSONCoding.decode([GitHubRepoPayload].self, from: data)
        return payloads.map { $0.toContract() }
    }

    public func listPullRequests(
        owner: String,
        repo: String,
        state: String = "open",
        token: String
    ) async throws -> [ForgePullRequest] {
        let path = "repos/\(owner)/\(repo)/pulls"
        let query = [URLQueryItem(name: "state", value: state)]
        let request = authorizedRequest(path: path, method: "GET", token: token, queryItems: query)
        let (data, response) = try await transport.send(request)
        try ensureSuccess(response: response, data: data)
        let payloads = try ForgeJSONCoding.decode([GitHubPRPayload].self, from: data)
        return payloads.map { $0.toContract() }
    }

    public func fetchPullRequest(
        owner: String,
        repo: String,
        number: Int,
        token: String
    ) async throws -> ForgePullRequest {
        let path = "repos/\(owner)/\(repo)/pulls/\(number)"
        let request = authorizedRequest(path: path, method: "GET", token: token)
        let (data, response) = try await transport.send(request)
        try ensureSuccess(response: response, data: data)
        let payload = try ForgeJSONCoding.decode(GitHubPRPayload.self, from: data)
        return payload.toContract()
    }

    public func createPullRequest(
        owner: String,
        repo: String,
        title: String,
        head: String,
        base: String,
        body: String = "",
        draft: Bool = false,
        token: String
    ) async throws -> ForgePullRequest {
        let path = "repos/\(owner)/\(repo)/pulls"
        var request = authorizedRequest(path: path, method: "POST", token: token)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try ForgeJSONCoding.encode(CreatePRBody(
            title: title,
            head: head,
            base: base,
            body: body,
            draft: draft
        ))

        let (data, response) = try await transport.send(request)
        try ensureSuccess(response: response, data: data)
        let payload = try ForgeJSONCoding.decode(GitHubPRPayload.self, from: data)
        return payload.toContract()
    }

    // MARK: - Helpers

    private func authorizedRequest(
        path: String,
        method: String,
        token: String,
        queryItems: [URLQueryItem] = []
    ) -> URLRequest {
        var components = URLComponents(
            url: apiBaseURL.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        )
        if !queryItems.isEmpty {
            components?.queryItems = queryItems
        }
        let url = components?.url ?? apiBaseURL.appendingPathComponent(path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        return request
    }

    private func ensureSuccess(response: HTTPURLResponse, data: Data) throws {
        guard response.isSuccessStatusCode else {
            throw ForgeError.httpError(
                statusCode: response.statusCode,
                message: ForgeJSONCoding.extractErrorMessage(from: data)
            )
        }
    }
}

// MARK: - DTOs

private struct DeviceTokenPayload: Decodable {
    let accessToken: String?
    let error: String?
    let errorDescription: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case error
        case errorDescription = "error_description"
    }
}

private struct GitHubUserPayload: Decodable {
    let login: String
}

private struct GitHubRepoPayload: Decodable {
    let id: Int
    let name: String
    let fullName: String
    let defaultBranch: String?
    let cloneURL: String
    let sshURL: String
    let isPrivate: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case fullName = "full_name"
        case defaultBranch = "default_branch"
        case cloneURL = "clone_url"
        case sshURL = "ssh_url"
        case isPrivate = "private"
    }

    func toContract() -> ForgeRepository {
        ForgeRepository(
            id: String(id),
            name: name,
            fullName: fullName,
            defaultBranch: defaultBranch ?? "main",
            cloneURLHTTPS: cloneURL,
            cloneURLSSH: sshURL,
            isPrivate: isPrivate
        )
    }
}

private struct GitHubPRPayload: Decodable {
    struct UserRef: Decodable {
        let login: String
    }
    struct BranchRef: Decodable {
        let ref: String
    }

    let id: Int
    let number: Int
    let title: String
    let user: UserRef
    let head: BranchRef
    let base: BranchRef
    let state: String
    let htmlURL: String
    let draft: Bool?

    enum CodingKeys: String, CodingKey {
        case id
        case number
        case title
        case user
        case head
        case base
        case state
        case htmlURL = "html_url"
        case draft
    }

    func toContract() -> ForgePullRequest {
        ForgePullRequest(
            id: id,
            number: number,
            title: title,
            author: user.login,
            sourceBranch: head.ref,
            targetBranch: base.ref,
            state: state,
            webURL: htmlURL,
            isDraft: draft ?? false
        )
    }
}

private struct CreatePRBody: Encodable {
    let title: String
    let head: String
    let base: String
    let body: String
    let draft: Bool
}
