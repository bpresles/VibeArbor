import Foundation
#if os(iOS)
import WebKit
#endif

/// Static allowlist resolver for `vibearbor-omp://local/<asset>` bundle resources.
/// Rejects path traversal, extra path segments, query strings, fragments, and non-allowlisted files.
public enum OmpStaticAssetResolver {
    public static let scheme = "vibearbor-omp"
    public static let host = "local"

    private static let allowlist: [String: String] = [
        "index.html": "text/html; charset=utf-8",
        "omp-ios.bundle.js": "text/javascript; charset=utf-8",
        "omp-ios-m7.bundle.js": "application/javascript; charset=utf-8",
        "pi_natives.wasm32-wasip1.wasm": "application/wasm",
    ]

    /// Validates `url` against the `vibearbor-omp://local` origin and static filename allowlist.
    public static func resolveFilename(for url: URL) -> (filename: String, mimeType: String)? {
        let rawString = url.absoluteString.lowercased()
        if rawString.contains("..") || rawString.contains("\\") || rawString.contains("%2e") || rawString.contains("%2f") || rawString.contains("%5c") {
            return nil
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        guard
            components.scheme?.lowercased() == scheme,
            components.host?.lowercased() == host,
            components.port == nil,
            components.user == nil,
            components.password == nil,
            components.percentEncodedQuery == nil,
            components.percentEncodedFragment == nil
        else {
            return nil
        }

        let rawPath = components.percentEncodedPath
        guard rawPath.hasPrefix("/") else {
            return nil
        }
        let filename = String(rawPath.dropFirst())
        guard
            !filename.isEmpty,
            !filename.contains("/"),
            !filename.contains("\\"),
            !filename.contains(".."),
            let mimeType = allowlist[filename]
        else {
            return nil
        }

        return (filename: filename, mimeType: mimeType)
    }
}

/// Matched internal bridge route under `vibearbor-omp://local/_va_bridge/*`.
public enum OmpBridgeRoute: Sendable, Equatable {
    case vfs(op: String)
    case vcsSnapshot
}

/// Validation result for `OmpBridgeRouteResolver`.
public enum OmpBridgeRouteResolution: Sendable, Equatable {
    case matched(OmpBridgeRoute)
    case rejected(statusCode: Int, reason: String)
}

/// Cross-platform route, method, and constant-time token validator for `vibearbor-omp://local/_va_bridge/*`.
public enum OmpBridgeRouteResolver {
    public static let allowedVfsOps: Set<String> = ["stat", "readdir", "read", "realpath"]
    public static let bridgeTokenHeader = "X-VA-Bridge-Token"
    public static let vfsPathHeader = "X-VA-VFS-Path"

    /// Returns `true` if `url` targets the `/_va_bridge` namespace on `vibearbor-omp://local`.
    public static func isBridgeRequestURL(_ url: URL) -> Bool {
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            let path = components.percentEncodedPath
            if path == "/_va_bridge" || path.hasPrefix("/_va_bridge/") {
                return true
            }
        }
        return url.path == "/_va_bridge" || url.path.hasPrefix("/_va_bridge/")
    }

    /// Validates `request` against the `/_va_bridge/*` route table, `GET`-only policy,
    /// origin/traversal rules, and constant-time `X-VA-Bridge-Token` match.
    public static func resolve(
        request: URLRequest,
        expectedToken: String
    ) -> OmpBridgeRouteResolution {
        guard let url = request.url else {
            return .rejected(statusCode: 400, reason: "Missing request URL.")
        }

        let rawString = url.absoluteString.lowercased()
        if rawString.contains("..")
            || rawString.contains("\\")
            || rawString.contains("%2e")
            || rawString.contains("%2f")
            || rawString.contains("%5c")
        {
            return .rejected(statusCode: 403, reason: "Rejected unsafe characters or traversal in bridge URL.")
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == OmpStaticAssetResolver.scheme,
              components.host?.lowercased() == OmpStaticAssetResolver.host,
              components.port == nil,
              components.user == nil,
              components.password == nil,
              components.percentEncodedQuery == nil,
              components.percentEncodedFragment == nil
        else {
            return .rejected(statusCode: 403, reason: "Invalid bridge origin, query, fragment, port, or credentials.")
        }

        let rawPath = components.percentEncodedPath
        guard rawPath.hasPrefix("/"), !rawPath.contains("//") else {
            return .rejected(statusCode: 403, reason: "Invalid bridge path.")
        }

        let segments = rawPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let matchedRoute: OmpBridgeRoute
        if segments.count == 3, segments[0] == "_va_bridge", segments[1] == "vfs" {
            let op = segments[2]
            guard allowedVfsOps.contains(op) else {
                return .rejected(statusCode: 400, reason: "Unsupported VFS bridge operation '\(op)'.")
            }
            matchedRoute = .vfs(op: op)
        } else if segments == ["_va_bridge", "vcs", "snapshot"] {
            matchedRoute = .vcsSnapshot
        } else {
            return .rejected(statusCode: 404, reason: "Unknown bridge endpoint.")
        }

        let method = (request.httpMethod ?? "GET").uppercased()
        guard method == "GET" else {
            return .rejected(statusCode: 405, reason: "Bridge endpoint only supports GET.")
        }

        let providedToken = headerValue(named: bridgeTokenHeader, in: request)
        guard !expectedToken.isEmpty,
              let providedToken,
              OmpVfsBridge.constantTimeEquals(expectedToken, providedToken)
        else {
            return .rejected(statusCode: 403, reason: "Missing or invalid \(bridgeTokenHeader).")
        }

        return .matched(matchedRoute)
    }

    private static func headerValue(named targetName: String, in request: URLRequest) -> String? {
        if let direct = request.value(forHTTPHeaderField: targetName) {
            return direct
        }
        guard let headers = request.allHTTPHeaderFields else {
            return nil
        }
        let lowered = targetName.lowercased()
        for (key, value) in headers where key.lowercased() == lowered {
            return value
        }
        return nil
    }
}

#if os(iOS)
/// Serves bundled `OmpRuntime` static assets and `/_va_bridge/*` endpoints to the `OmpWebKitHost` `WKWebView`
/// under `vibearbor-omp://local`.
@MainActor
public final class OmpSchemeHandler: NSObject, WKURLSchemeHandler {
    private let bundle: Bundle
    private let vfsBridge: OmpVfsBridge?
    private let worktreeRootProvider: (@MainActor () -> String)?
    private let vcsSnapshotProvider: (() -> Data?)?
    private var activeTaskIDs: Set<ObjectIdentifier> = []

    public init(
        bundle: Bundle = .main,
        vfsBridge: OmpVfsBridge? = nil,
        worktreeRootProvider: (@MainActor () -> String)? = nil,
        vcsSnapshotProvider: (() -> Data?)? = nil
    ) {
        self.bundle = bundle
        self.vfsBridge = vfsBridge
        self.worktreeRootProvider = worktreeRootProvider
        self.vcsSnapshotProvider = vcsSnapshotProvider
        super.init()
    }

    public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        activeTaskIDs.insert(taskID)

        guard let requestURL = urlSchemeTask.request.url else {
            activeTaskIDs.remove(taskID)
            let fallbackURL = URL(string: "vibearbor-omp://local/invalid")!
            deliverErrorResponse(to: urlSchemeTask, url: fallbackURL, statusCode: 403)
            return
        }

        if OmpBridgeRouteResolver.isBridgeRequestURL(requestURL) {
            handleBridgeRequest(urlSchemeTask, taskID: taskID, requestURL: requestURL)
            return
        }

        guard let resolved = OmpStaticAssetResolver.resolveFilename(for: requestURL) else {
            activeTaskIDs.remove(taskID)
            deliverErrorResponse(to: urlSchemeTask, url: requestURL, statusCode: 403)
            return
        }

        let baseURL = bundle.url(forResource: "OmpRuntime", withExtension: nil)
            ?? bundle.bundleURL.appendingPathComponent("OmpRuntime", isDirectory: true)
        let fileURL = baseURL.appendingPathComponent(resolved.filename, isDirectory: false)

        let taskBox = OmpSchemeTaskBox(urlSchemeTask)
        Task { @MainActor [weak self] in
            let data = await Task.detached(priority: .userInitiated) {
                try? Data(contentsOf: fileURL)
            }.value

            guard let self, self.activeTaskIDs.remove(taskID) != nil else {
                return
            }

            let task = taskBox.value
            guard let data else {
                self.deliverErrorResponse(to: task, url: requestURL, statusCode: 404)
                return
            }

            self.deliverResponse(to: task, url: requestURL, statusCode: 200, data: data, mimeType: resolved.mimeType)
        }
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        activeTaskIDs.remove(ObjectIdentifier(urlSchemeTask))
    }

    private func handleBridgeRequest(
        _ urlSchemeTask: any WKURLSchemeTask,
        taskID: ObjectIdentifier,
        requestURL: URL
    ) {
        guard let vfsBridge else {
            activeTaskIDs.remove(taskID)
            deliverErrorResponse(to: urlSchemeTask, url: requestURL, statusCode: 503)
            return
        }

        switch OmpBridgeRouteResolver.resolve(request: urlSchemeTask.request, expectedToken: vfsBridge.bridgeToken) {
        case let .rejected(statusCode, _):
            activeTaskIDs.remove(taskID)
            deliverErrorResponse(to: urlSchemeTask, url: requestURL, statusCode: statusCode)

        case let .matched(.vfs(op)):
            let encodedPath = urlSchemeTask.request.value(forHTTPHeaderField: OmpBridgeRouteResolver.vfsPathHeader) ?? ""
            let worktreeRoot = worktreeRootProvider?() ?? ""
            let taskBox = OmpSchemeTaskBox(urlSchemeTask)

            Task { @MainActor [weak self] in
                let result = await Task.detached(priority: .userInitiated) {
                    vfsBridge.handleSyncGet(op: op, encodedPath: encodedPath, worktreeRoot: worktreeRoot)
                }.value

                guard let self, self.activeTaskIDs.remove(taskID) != nil else {
                    return
                }

                self.deliverResponse(
                    to: taskBox.value,
                    url: requestURL,
                    statusCode: result.status,
                    data: result.data,
                    mimeType: result.mime
                )
            }

        case .matched(.vcsSnapshot):
            activeTaskIDs.remove(taskID)
            guard let vcsSnapshotProvider else {
                deliverErrorResponse(to: urlSchemeTask, url: requestURL, statusCode: 503)
                return
            }
            guard let snapshotData = vcsSnapshotProvider() else {
                deliverErrorResponse(to: urlSchemeTask, url: requestURL, statusCode: 404)
                return
            }
            deliverResponse(
                to: urlSchemeTask,
                url: requestURL,
                statusCode: 200,
                data: snapshotData,
                mimeType: "application/json; charset=utf-8"
            )
        }
    }

    private func deliverResponse(
        to task: any WKURLSchemeTask,
        url: URL,
        statusCode: Int,
        data: Data,
        mimeType: String
    ) {
        let headers: [String: String] = [
            "Content-Type": mimeType,
            "Content-Length": "\(data.count)",
            "Access-Control-Allow-Origin": "vibearbor-omp://local",
            "Cache-Control": "no-store",
        ]
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) else {
            deliverErrorResponse(to: task, url: url, statusCode: 500)
            return
        }

        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    private func deliverErrorResponse(to task: any WKURLSchemeTask, url: URL, statusCode: Int) {
        let headers: [String: String] = [
            "Content-Type": "text/plain; charset=utf-8",
            "Content-Length": "0",
            "Access-Control-Allow-Origin": "vibearbor-omp://local",
            "Cache-Control": "no-store",
        ]
        if let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) {
            task.didReceive(response)
            task.didReceive(Data())
            task.didFinish()
        } else {
            task.didFailWithError(NSError(
                domain: "OmpSchemeHandler",
                code: statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Asset error (\(statusCode))"]
            ))
        }
    }
}

private final class OmpSchemeTaskBox: @unchecked Sendable {
    let value: any WKURLSchemeTask

    init(_ value: any WKURLSchemeTask) {
        self.value = value
    }
}
#endif
