import Foundation
import VibeArborContracts

/// GitLab REST API v4 client supporting `gitlab.com` and custom self-hosted instances.
public struct GitLabForgeClient: Sendable {
    public static let defaultHostURL = "https://gitlab.com"

    private let transport: HTTPTransport

    public init(transport: HTTPTransport = URLSessionHTTPTransport()) {
        self.transport = transport
    }

    /// Validates and normalizes a GitLab host URL.
    /// Enforces `https://` strictly unless `allowInsecureLocalLAN == true` and the host is a loopback/LAN address.
    public static func normalizeAndValidateHostURL(
        _ rawHostURL: String,
        allowInsecureLocalLAN: Bool = false
    ) throws -> URL {
        let trimmed = rawHostURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ForgeError.invalidURL(rawHostURL)
        }

        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard var components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            throw ForgeError.invalidURL(rawHostURL)
        }

        if scheme == "http" {
            guard allowInsecureLocalLAN, isLocalOrLANHost(host) else {
                throw ForgeError.insecureTransport(
                    "Plaintext HTTP is blocked for '\(host)'. Use https:// or explicitly opt in for a local/LAN host."
                )
            }
        } else if scheme != "https" {
            throw ForgeError.invalidURL(rawHostURL)
        }

        components.path = ""
        components.query = nil
        components.fragment = nil
        guard let normalized = components.url else {
            throw ForgeError.invalidURL(rawHostURL)
        }
        return normalized
    }

    public func fetchUser(
        hostURL: String = GitLabForgeClient.defaultHostURL,
        token: String,
        allowInsecureLocalLAN: Bool = false
    ) async throws -> String {
        let baseURL = try Self.normalizeAndValidateHostURL(
            hostURL,
            allowInsecureLocalLAN: allowInsecureLocalLAN
        )
        let request = authorizedRequest(baseURL: baseURL, path: "api/v4/user", method: "GET", token: token)
        let (data, response) = try await transport.send(request)
        try ensureSuccess(response: response, data: data)
        let payload = try ForgeJSONCoding.decode(GitLabUserPayload.self, from: data)
        return payload.username
    }

    public func listProjects(
        hostURL: String = GitLabForgeClient.defaultHostURL,
        token: String,
        perPage: Int = 50,
        allowInsecureLocalLAN: Bool = false
    ) async throws -> [ForgeRepository] {
        let baseURL = try Self.normalizeAndValidateHostURL(
            hostURL,
            allowInsecureLocalLAN: allowInsecureLocalLAN
        )
        let query = [
            URLQueryItem(name: "membership", value: "true"),
            URLQueryItem(name: "per_page", value: "\(perPage)"),
        ]
        let request = authorizedRequest(
            baseURL: baseURL,
            path: "api/v4/projects",
            method: "GET",
            token: token,
            queryItems: query
        )
        let (data, response) = try await transport.send(request)
        try ensureSuccess(response: response, data: data)
        let payloads = try ForgeJSONCoding.decode([GitLabProjectPayload].self, from: data)
        return payloads.map { $0.toContract() }
    }

    public func listMergeRequests(
        hostURL: String = GitLabForgeClient.defaultHostURL,
        projectIDOrPath: String,
        state: String = "opened",
        token: String,
        allowInsecureLocalLAN: Bool = false
    ) async throws -> [ForgePullRequest] {
        let baseURL = try Self.normalizeAndValidateHostURL(
            hostURL,
            allowInsecureLocalLAN: allowInsecureLocalLAN
        )
        let encodedProject = Self.encodeProjectPath(projectIDOrPath)
        let query = [URLQueryItem(name: "state", value: state)]
        let request = authorizedRequest(
            baseURL: baseURL,
            path: "api/v4/projects/\(encodedProject)/merge_requests",
            method: "GET",
            token: token,
            queryItems: query
        )
        let (data, response) = try await transport.send(request)
        try ensureSuccess(response: response, data: data)
        let payloads = try ForgeJSONCoding.decode([GitLabMRPayload].self, from: data)
        return payloads.map { $0.toContract() }
    }

    public func createMergeRequest(
        hostURL: String = GitLabForgeClient.defaultHostURL,
        projectIDOrPath: String,
        title: String,
        sourceBranch: String,
        targetBranch: String,
        description: String = "",
        token: String,
        allowInsecureLocalLAN: Bool = false
    ) async throws -> ForgePullRequest {
        let baseURL = try Self.normalizeAndValidateHostURL(
            hostURL,
            allowInsecureLocalLAN: allowInsecureLocalLAN
        )
        let encodedProject = Self.encodeProjectPath(projectIDOrPath)
        var request = authorizedRequest(
            baseURL: baseURL,
            path: "api/v4/projects/\(encodedProject)/merge_requests",
            method: "POST",
            token: token
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try ForgeJSONCoding.encode(CreateMRBody(
            title: title,
            sourceBranch: sourceBranch,
            targetBranch: targetBranch,
            description: description
        ))

        let (data, response) = try await transport.send(request)
        try ensureSuccess(response: response, data: data)
        let payload = try ForgeJSONCoding.decode(GitLabMRPayload.self, from: data)
        return payload.toContract()
    }

    // MARK: - Helpers

    private func authorizedRequest(
        baseURL: URL,
        path: String,
        method: String,
        token: String,
        queryItems: [URLQueryItem] = []
    ) -> URLRequest {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        components.path = "/" + path
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        let url = components.url ?? baseURL.appendingPathComponent(path)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(token, forHTTPHeaderField: "PRIVATE-TOKEN")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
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

    private static func encodeProjectPath(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func isLocalOrLANHost(_ host: String) -> Bool {
        if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") {
            return true
        }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else {
            return false
        }
        if octets[0] == 10 { return true }
        if octets[0] == 192 && octets[1] == 168 { return true }
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
        return false
    }
}

// MARK: - DTOs

private struct GitLabUserPayload: Decodable {
    let username: String
}

private struct GitLabProjectPayload: Decodable {
    let id: Int
    let name: String
    let pathWithNamespace: String
    let defaultBranch: String?
    let httpURLToRepo: String
    let sshURLToRepo: String
    let visibility: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case pathWithNamespace = "path_with_namespace"
        case defaultBranch = "default_branch"
        case httpURLToRepo = "http_url_to_repo"
        case sshURLToRepo = "ssh_url_to_repo"
        case visibility
    }

    func toContract() -> ForgeRepository {
        ForgeRepository(
            id: String(id),
            name: name,
            fullName: pathWithNamespace,
            defaultBranch: defaultBranch ?? "main",
            cloneURLHTTPS: httpURLToRepo,
            cloneURLSSH: sshURLToRepo,
            isPrivate: (visibility ?? "private") != "public"
        )
    }
}

private struct GitLabMRPayload: Decodable {
    struct AuthorRef: Decodable {
        let username: String
    }

    let id: Int
    let iid: Int
    let title: String
    let author: AuthorRef
    let sourceBranch: String
    let targetBranch: String
    let state: String
    let webURL: String
    let draft: Bool?
    let workInProgress: Bool?

    enum CodingKeys: String, CodingKey {
        case id
        case iid
        case title
        case author
        case sourceBranch = "source_branch"
        case targetBranch = "target_branch"
        case state
        case webURL = "web_url"
        case draft
        case workInProgress = "work_in_progress"
    }

    func toContract() -> ForgePullRequest {
        ForgePullRequest(
            id: id,
            number: iid,
            title: title,
            author: author.username,
            sourceBranch: sourceBranch,
            targetBranch: targetBranch,
            state: state,
            webURL: webURL,
            isDraft: draft ?? workInProgress ?? false
        )
    }
}

private struct CreateMRBody: Encodable {
    let title: String
    let sourceBranch: String
    let targetBranch: String
    let description: String

    enum CodingKeys: String, CodingKey {
        case title
        case sourceBranch = "source_branch"
        case targetBranch = "target_branch"
        case description
    }
}
