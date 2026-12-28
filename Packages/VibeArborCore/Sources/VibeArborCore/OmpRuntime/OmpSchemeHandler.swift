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
        "pi_natives.wasm32-wasip1.wasm": "application/wasm",
    ]

    /// Validates `url` against the `vibearbor-omp://local` origin and static 3-file allowlist.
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

#if os(iOS)
/// Serves bundled `OmpRuntime` static assets to the `OmpWebKitHost` `WKWebView` under `vibearbor-omp://local`.
@MainActor
public final class OmpSchemeHandler: NSObject, WKURLSchemeHandler {
    private let bundle: Bundle
    private var activeTaskIDs: Set<ObjectIdentifier> = []

    public init(bundle: Bundle = .main) {
        self.bundle = bundle
        super.init()
    }

    public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        activeTaskIDs.insert(taskID)

        guard let requestURL = urlSchemeTask.request.url,
              let resolved = OmpStaticAssetResolver.resolveFilename(for: requestURL)
        else {
            activeTaskIDs.remove(taskID)
            let fallbackURL = urlSchemeTask.request.url ?? URL(string: "vibearbor-omp://local/invalid")!
            deliverErrorResponse(to: urlSchemeTask, url: fallbackURL, statusCode: 403)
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

            let headers: [String: String] = [
                "Content-Type": resolved.mimeType,
                "Content-Length": "\(data.count)",
                "Access-Control-Allow-Origin": "vibearbor-omp://local",
                "Cache-Control": "no-store",
            ]
            guard let response = HTTPURLResponse(
                url: requestURL,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            ) else {
                self.deliverErrorResponse(to: task, url: requestURL, statusCode: 404)
                return
            }

            task.didReceive(response)
            task.didReceive(data)
            task.didFinish()
        }
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        activeTaskIDs.remove(ObjectIdentifier(urlSchemeTask))
    }

    private func deliverErrorResponse(to task: any WKURLSchemeTask, url: URL, statusCode: Int) {
        let headers: [String: String] = [
            "Content-Type": "text/plain; charset=utf-8",
            "Content-Length": "0",
            "Access-Control-Allow-Origin": "vibearbor-omp://local",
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
