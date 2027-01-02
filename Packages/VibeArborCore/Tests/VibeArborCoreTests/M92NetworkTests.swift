import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

// MARK: - Thread-Safe Per-Host Mock URLProtocol

private final class MockURLRegistry: @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> MockResponse

    enum MockResponse: Sendable {
        case success(statusCode: Int, headers: [String: String], body: Data)
        case chunked(statusCode: Int, headers: [String: String], chunks: [Data], delayBetweenChunksMs: Int)
        case redirect(statusCode: Int, location: String, headers: [String: String])
        case hang(seconds: TimeInterval)
    }

    static let shared = MockURLRegistry()

    private let lock = NSLock()
    private var handlersByHost: [String: Handler] = [:]

    func register(host: String, handler: @escaping Handler) {
        lock.withLock {
            handlersByHost[host.lowercased()] = handler
        }
    }

    func unregister(host: String) {
        _ = lock.withLock {
            handlersByHost.removeValue(forKey: host.lowercased())
        }
    }

    func handler(for request: URLRequest) -> Handler? {
        guard let host = request.url?.host?.lowercased() else { return nil }
        return lock.withLock { handlersByHost[host] }
    }
}

private final class M92MockURLProtocol: URLProtocol, @unchecked Sendable {
    private let cancelLock = NSLock()
    private var cancelled = false

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = MockURLRegistry.shared.handler(for: request) else {
            let err = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost, userInfo: [
                NSLocalizedDescriptionKey: "No mock handler for host '\(request.url?.host ?? "")'",
            ])
            client?.urlProtocol(self, didFailWithError: err)
            return
        }

        do {
            let mock = try handler(request)
            guard let url = request.url else { return }

            switch mock {
            case let .success(statusCode, headers, body):
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !body.isEmpty {
                    client?.urlProtocol(self, didLoad: body)
                }
                client?.urlProtocolDidFinishLoading(self)

            case let .chunked(statusCode, headers, chunks, delayMs):
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    guard let self else { return }
                    for chunk in chunks {
                        if self.isCancelled() { return }
                        self.client?.urlProtocol(self, didLoad: chunk)
                        if delayMs > 0 {
                            Thread.sleep(forTimeInterval: Double(delayMs) / 1000.0)
                        }
                    }
                    if !self.isCancelled() {
                        self.client?.urlProtocolDidFinishLoading(self)
                    }
                }

            case let .redirect(statusCode, location, headers):
                var merged = headers
                merged["Location"] = location
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: statusCode,
                    httpVersion: "HTTP/1.1",
                    headerFields: merged
                )!
                let targetURL = URL(string: location, relativeTo: url)?.absoluteURL ?? URL(string: location)!
                var nextReq = URLRequest(url: targetURL)
                nextReq.httpMethod = request.httpMethod
                nextReq.allHTTPHeaderFields = request.allHTTPHeaderFields
                client?.urlProtocol(self, wasRedirectedTo: nextReq, redirectResponse: response)
                // Per URLProtocol contract, if the delegate declines to follow (completionHandler(nil)),
                // stopLoading() is not called and the protocol should deliver the 3xx response itself.
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.02) { [weak self] in
                    guard let self, !self.isCancelled() else { return }
                    self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    self.client?.urlProtocolDidFinishLoading(self)
                }

            case let .hang(seconds):
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { [weak self] in
                    guard let self, !self.isCancelled() else { return }
                    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                    self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    self.client?.urlProtocolDidFinishLoading(self)
                }
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        cancelLock.withLock { cancelled = true }
    }

    private func isCancelled() -> Bool {
        cancelLock.withLock { cancelled }
    }
}

private func makeMockURLSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [M92MockURLProtocol.self]
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCache = nil
    return URLSession(configuration: config)
}

private func uniqueHost(_ prefix: String) -> String {
    "\(prefix)-\(UUID().uuidString.lowercased()).example.com"
}

// MARK: - M9.2 Test Suite

@Suite("M9.2 Controlled Outbound Network, SSRF Guard, Curl & Audit Log")
struct M92NetworkTests {
    // MARK: - WebFetchService Content Conversion

    @Test("HTMLToMarkdownConverter strips scripts/styles/svg/comments, blocks javascript: links, and decodes entities")
    func htmlToMarkdownAndTextConversion() async throws {
        let host = uniqueHost("html")
        defer { MockURLRegistry.shared.unregister(host: host) }

        let html = """
        <!doctype html>
        <html>
        <head>
            <title>Docs</title>
            <style>.hidden { display: none; }</style>
            <script>alert("xss");</script>
        </head>
        <body>
            <!-- secret comment -->
            <h1>Tokio &amp; Rust Guide</h1>
            <noscript>Enable JS</noscript>
            <svg><path d="M0 0"/></svg>
            <p>Read the <a href="https://docs.rs/tokio">Tokio &quot;Docs&quot;</a> or <a href="javascript:alert(1)">bad link</a>.</p>
            <ul>
                <li>First &lt;item&gt;</li>
                <li>Second&#39;s value&nbsp;&#x26; third &#65;</li>
            </ul>
            <pre><code class="language-rust">let x = 1 &amp;&amp; 2;</code></pre>
        </body>
        </html>
        """

        MockURLRegistry.shared.register(host: host) { _ in
            .success(
                statusCode: 200,
                headers: ["Content-Type": "text/html; charset=utf-8"],
                body: Data(html.utf8)
            )
        }

        let service = WebFetchService(urlSession: makeMockURLSession())
        let mdResult = try await service.fetch(urlString: "https://\(host)/guide", format: .markdown)

        #expect(mdResult.httpStatus == 200)
        #expect(!mdResult.isBinaryOmitted)
        #expect(!mdResult.content.contains("alert(\"xss\")"))
        #expect(!mdResult.content.contains("display: none"))
        #expect(!mdResult.content.contains("Enable JS"))
        #expect(!mdResult.content.contains("secret comment"))
        #expect(!mdResult.content.contains("M0 0"))
        #expect(!mdResult.content.contains("javascript:"))
        #expect(mdResult.content.contains("# Tokio & Rust Guide"))
        #expect(mdResult.content.contains("[Tokio \"Docs\"](https://docs.rs/tokio)"))
        #expect(mdResult.content.contains("bad link"))
        #expect(mdResult.content.contains("- First <item>"))
        #expect(mdResult.content.contains("- Second's value & third A"))
        #expect(mdResult.content.contains("```\nlet x = 1 && 2;\n```"))

        let textResult = try await service.fetch(urlString: "https://\(host)/guide", format: .text)
        #expect(textResult.content.contains("Tokio & Rust Guide"))
        #expect(!textResult.content.contains("# Tokio"))

        let rawResult = try await service.fetch(urlString: "https://\(host)/guide", format: .raw)
        #expect(rawResult.content.contains("<h1>Tokio &amp; Rust Guide</h1>"))
    }

    @Test("WebFetchService pretty-prints JSON and formats RSS and Atom XML feeds")
    func jsonRssAndAtomFormatting() async throws {
        let jsonHost = uniqueHost("json")
        let rssHost = uniqueHost("rss")
        let atomHost = uniqueHost("atom")
        defer {
            MockURLRegistry.shared.unregister(host: jsonHost)
            MockURLRegistry.shared.unregister(host: rssHost)
            MockURLRegistry.shared.unregister(host: atomHost)
        }

        MockURLRegistry.shared.register(host: jsonHost) { _ in
            .success(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"b":2,"a":{"nested":true}}"#.utf8)
            )
        }

        let rssXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>VibeArbor Releases</title>
            <item>
              <title>Release 1.2</title>
              <link>https://vibearbor.app/releases/1.2</link>
              <pubDate>Mon, 28 Dec 2026 10:00:00 GMT</pubDate>
              <description>&lt;p&gt;Added &lt;b&gt;WebFetch&lt;/b&gt; support.&lt;/p&gt;</description>
            </item>
          </channel>
        </rss>
        """
        MockURLRegistry.shared.register(host: rssHost) { _ in
            .success(
                statusCode: 200,
                headers: ["Content-Type": "application/rss+xml"],
                body: Data(rssXML.utf8)
            )
        }

        let atomXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>Swift Changelog</title>
          <entry>
            <title>Swift 6.2 Update</title>
            <link href="https://swift.org/blog/6-2" rel="alternate"/>
            <updated>2026-12-29T00:00:00Z</updated>
            <summary>Concurrency improvements</summary>
          </entry>
        </feed>
        """
        MockURLRegistry.shared.register(host: atomHost) { _ in
            .success(
                statusCode: 200,
                headers: ["Content-Type": "application/atom+xml"],
                body: Data(atomXML.utf8)
            )
        }

        let service = WebFetchService(urlSession: makeMockURLSession())

        let jsonRes = try await service.fetch(urlString: "https://\(jsonHost)/api")
        #expect(jsonRes.content.contains("\n"))
        #expect(jsonRes.content.contains("\"nested\" : true"))

        let rssRes = try await service.fetch(urlString: "https://\(rssHost)/feed.xml")
        #expect(rssRes.content.contains("# VibeArbor Releases"))
        #expect(rssRes.content.contains("## Release 1.2"))
        #expect(rssRes.content.contains("Link: https://vibearbor.app/releases/1.2"))
        #expect(rssRes.content.contains("Added WebFetch support."))

        let atomRes = try await service.fetch(urlString: "https://\(atomHost)/atom.xml")
        #expect(atomRes.content.contains("# Swift Changelog"))
        #expect(atomRes.content.contains("## Swift 6.2 Update"))
        #expect(atomRes.content.contains("Link: https://swift.org/blog/6-2"))
        #expect(atomRes.content.contains("Concurrency improvements"))
    }

    @Test("WebFetchService omits binary MIME payloads without dumping raw bytes")
    func binaryMimeRefusal() async throws {
        let host = uniqueHost("bin")
        defer { MockURLRegistry.shared.unregister(host: host) }

        let binaryBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0xFF, 0xFE, 0x00])
        MockURLRegistry.shared.register(host: host) { _ in
            .success(
                statusCode: 200,
                headers: ["Content-Type": "image/png"],
                body: binaryBytes
            )
        }

        let service = WebFetchService(urlSession: makeMockURLSession())
        let result = try await service.fetch(urlString: "https://\(host)/logo.png")
        #expect(result.isBinaryOmitted == true)
        #expect(result.content.contains("Binary content omitted"))
        #expect(result.content.contains("image/png"))
        #expect(result.content.contains("bytes=\(binaryBytes.count)"))
    }

    @Test("WebFetchService enforces 2 MiB download cap on Content-Length and streaming chunks")
    func enforces2MiBDownloadCap() async throws {
        let headerHost = uniqueHost("cap-hdr")
        let streamHost = uniqueHost("cap-stream")
        defer {
            MockURLRegistry.shared.unregister(host: headerHost)
            MockURLRegistry.shared.unregister(host: streamHost)
        }

        let overLimit = WebFetchService.defaultMaxDownloadBytes + 1024
        MockURLRegistry.shared.register(host: headerHost) { _ in
            .success(
                statusCode: 200,
                headers: [
                    "Content-Type": "text/plain",
                    "Content-Length": "\(overLimit)",
                ],
                body: Data("ok".utf8)
            )
        }

        let halfMeg = Data(repeating: 0x41, count: 512 * 1024)
        MockURLRegistry.shared.register(host: streamHost) { _ in
            .chunked(
                statusCode: 200,
                headers: ["Content-Type": "text/plain"],
                chunks: [halfMeg, halfMeg, halfMeg, halfMeg, halfMeg], // 2.5 MiB total
                delayBetweenChunksMs: 1
            )
        }

        let service = WebFetchService(urlSession: makeMockURLSession())

        do {
            _ = try await service.fetch(urlString: "https://\(headerHost)/big")
            Issue.record("Expected Content-Length > 2 MiB to fail")
        } catch let err as WebFetchError {
            if case .responseTooLarge = err {
                // expected
            } else {
                Issue.record("Expected .responseTooLarge, got \(err)")
            }
        }

        do {
            _ = try await service.fetch(urlString: "https://\(streamHost)/stream")
            Issue.record("Expected streaming > 2 MiB to fail")
        } catch let err as WebFetchError {
            if case .responseTooLarge = err {
                // expected
            } else {
                Issue.record("Expected .responseTooLarge for streaming, got \(err)")
            }
        }
    }

    @Test("WebFetchService enforces request timeout")
    func enforcesTimeout() async throws {
        let host = uniqueHost("slow")
        defer { MockURLRegistry.shared.unregister(host: host) }

        MockURLRegistry.shared.register(host: host) { _ in
            .hang(seconds: 2.0)
        }

        let service = WebFetchService(urlSession: makeMockURLSession(), defaultTimeoutSeconds: 0.15)
        do {
            _ = try await service.fetch(urlString: "https://\(host)/slow", timeoutSeconds: 0.15)
            Issue.record("Expected request timeout")
        } catch let err as WebFetchError {
            if case .timedOut = err {
                // expected
            } else {
                Issue.record("Expected .timedOut, got \(err)")
            }
        }
    }

    // MARK: - SSRF & Redirect Security

    @Test("WebFetchService blocks SSRF targets, metadata IPs, private CIDRs, loopback, .local, and dangerous schemes")
    func blocksSSRFInitialTargets() async throws {
        let service = WebFetchService(urlSession: makeMockURLSession())
        let auditLog = NetworkAuditLog()

        let blockedTargets = [
            "https://169.254.169.254/latest/meta-data/",
            "http://169.254.169.254/latest/meta-data/",
            "https://10.0.0.1/admin",
            "https://192.168.1.1/router",
            "https://172.16.0.5/internal",
            "https://100.64.0.1/tailscale",
            "https://127.0.0.1:8080/health",
            "http://127.0.0.1:8080/health",
            "https://localhost:3000/",
            "https://[::1]:8080/",
            "https://[::ffff:169.254.169.254]/",
            "https://printer.local/status",
            "https://metadata.google.internal/computeMetadata/v1/",
            "file:///etc/passwd",
            "data:text/html,<script>alert(1)</script>",
            "javascript:alert(1)",
            "ftp://example.com/file",
        ]

        for target in blockedTargets {
            do {
                _ = try await service.fetch(urlString: target, auditLog: auditLog)
                Issue.record("Expected SSRF block for '\(target)'")
            } catch let err as WebFetchError {
                #expect(err.isSSRFBlock, "Expected .blockedSSRF for '\(target)', got \(err)")
            }
        }

        let entries = auditLog.entries()
        #expect(entries.count == blockedTargets.count)
        #expect(entries.allSatisfy { $0.decision == .blockedSSRF })
    }

    @Test("WebFetchService blocks SSRF redirects and strips Authorization, Cookie, and Proxy-Authorization on cross-origin redirect")
    func redirectSSRFAndHeaderStripping() async throws {
        let startHost = uniqueHost("redir-start")
        let otherHost = uniqueHost("redir-other")
        let ssrfStartHost = uniqueHost("redir-ssrf")
        defer {
            MockURLRegistry.shared.unregister(host: startHost)
            MockURLRegistry.shared.unregister(host: otherHost)
            MockURLRegistry.shared.unregister(host: ssrfStartHost)
        }

        // 1. Redirect to metadata/private/loopback must be blocked
        MockURLRegistry.shared.register(host: ssrfStartHost) { _ in
            .redirect(statusCode: 302, location: "http://169.254.169.254/latest/meta-data", headers: [:])
        }
        let service = WebFetchService(urlSession: makeMockURLSession())
        do {
            _ = try await service.fetch(urlString: "https://\(ssrfStartHost)/go")
            Issue.record("Expected redirect to 169.254.169.254 to be blocked")
        } catch let err as WebFetchError {
            #expect(err.isSSRFBlock)
        }

        // 2. Cross-origin redirect must strip Authorization, Cookie, Proxy-Authorization
        final class HeaderBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: [String: String] = [:]
            func set(_ v: [String: String]) { lock.withLock { value = v } }
            func get() -> [String: String] { lock.withLock { value } }
        }
        let capturedHeaders = HeaderBox()

        MockURLRegistry.shared.register(host: startHost) { _ in
            .redirect(statusCode: 302, location: "https://\(otherHost)/dest", headers: [:])
        }
        MockURLRegistry.shared.register(host: otherHost) { req in
            capturedHeaders.set(req.allHTTPHeaderFields ?? [:])
            return .success(statusCode: 200, headers: ["Content-Type": "text/plain"], body: Data("ok".utf8))
        }

        let curlRes = await service.executeCurl(
            argv: [
                "-L",
                "-H", "Authorization: Bearer topsecret",
                "-H", "Cookie: session=xyz",
                "-H", "Proxy-Authorization: Basic abc",
                "-H", "X-Safe: keep-me",
                "https://\(startHost)/entry",
            ],
            cwd: FileManager.default.temporaryDirectory.path
        )
        #expect(curlRes.exitCode == 0)
        #expect(curlRes.stdout == "ok")

        let observed = capturedHeaders.get()
        let lowerKeys = Set(observed.keys.map { $0.lowercased() })
        #expect(!lowerKeys.contains("authorization"))
        #expect(!lowerKeys.contains("cookie"))
        #expect(!lowerKeys.contains("proxy-authorization"))
        #expect(observed["X-Safe"] == "keep-me")
    }

    // MARK: - executeCurl

    @Test("WebFetchService.executeCurl handles -I, -X POST -H -d, -f, -w, -o inside sandbox, and denies escapes/unsafe flags")
    func executeCurlFlagsAndSandbox() async throws {
        let host = uniqueHost("curl")
        defer { MockURLRegistry.shared.unregister(host: host) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-curl-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let protectedDB = tempDir.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        try FileManager.default.createDirectory(at: protectedDB, withIntermediateDirectories: true)

        MockURLRegistry.shared.register(host: host) { req in
            let path = req.url?.path ?? "/"
            if req.httpMethod == "HEAD" {
                return .success(statusCode: 204, headers: ["X-Head-Ok": "yes"], body: Data())
            }
            if path == "/missing" {
                return .success(statusCode: 404, headers: ["Content-Type": "text/plain"], body: Data("not found".utf8))
            }
            if req.httpMethod == "POST" {
                let bodyData: Data? = if let direct = req.httpBody {
                    direct
                } else if let stream = req.httpBodyStream {
                    {
                        stream.open()
                        defer { stream.close() }
                        var collected = Data()
                        var buf = [UInt8](repeating: 0, count: 4096)
                        while stream.hasBytesAvailable {
                            let readCount = stream.read(&buf, maxLength: buf.count)
                            if readCount > 0 {
                                collected.append(buf, count: readCount)
                            } else {
                                break
                            }
                        }
                        return collected
                    }()
                } else {
                    nil
                }
                let bodyStr = bodyData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let customHdr = req.value(forHTTPHeaderField: "X-Token") ?? ""
                return .success(
                    statusCode: 201,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"token":"\#(customHdr)","body":\#(bodyStr)}"#.utf8)
                )
            }
            return .success(
                statusCode: 200,
                headers: ["Content-Type": "text/plain"],
                body: Data("hello-curl".utf8)
            )
        }

        let service = WebFetchService(urlSession: makeMockURLSession())
        let sandbox = SandboxPolicy(sandboxRoot: tempDir.path)

        // -I (HEAD)
        let headRes = await service.executeCurl(argv: ["-I", "https://\(host)/ping"], cwd: tempDir.path, sandbox: sandbox)
        #expect(headRes.exitCode == 0)
        #expect(headRes.stdout.contains("HTTP/1.1 204"))
        #expect(headRes.stdout.contains("X-Head-Ok: yes"))

        // -X POST -H -d
        let postRes = await service.executeCurl(
            argv: ["-s", "-X", "POST", "-H", "X-Token: t123", "-d", #"{"n":1}"#, "https://\(host)/submit"],
            cwd: tempDir.path,
            sandbox: sandbox
        )
        #expect(postRes.exitCode == 0)
        #expect(postRes.stdout.contains(#""token":"t123""#))
        #expect(postRes.stdout.contains(#""body":{"n":1}"#))

        // -f on 404
        let failRes = await service.executeCurl(
            argv: ["-f", "-w", "%{http_code}", "https://\(host)/missing"],
            cwd: tempDir.path,
            sandbox: sandbox
        )
        #expect(failRes.exitCode == 22)
        #expect(failRes.stdout == "404")
        #expect(failRes.stderr.contains("404"))

        // -w '%{http_code}'
        let writeOutRes = await service.executeCurl(
            argv: ["-s", "-w", "|%{http_code}|%{size_download}|%{content_type}", "https://\(host)/hello"],
            cwd: tempDir.path,
            sandbox: sandbox
        )
        #expect(writeOutRes.exitCode == 0)
        #expect(writeOutRes.stdout == "hello-curl|200|10|text/plain")

        // -o <file> inside sandbox
        let outRes = await service.executeCurl(
            argv: ["-s", "-o", "downloads/out.txt", "https://\(host)/hello"],
            cwd: tempDir.path,
            sandbox: sandbox
        )
        #expect(outRes.exitCode == 0)
        #expect(outRes.stdout.isEmpty)
        let saved = try String(contentsOf: tempDir.appendingPathComponent("downloads/out.txt"), encoding: .utf8)
        #expect(saved == "hello-curl")

        // -o ../escape denied
        let escapeRes = await service.executeCurl(
            argv: ["-o", "../escape.txt", "https://\(host)/hello"],
            cwd: tempDir.path,
            sandbox: sandbox
        )
        #expect(escapeRes.exitCode != 0)
        #expect(escapeRes.stderr.contains("escapes sandbox"))

        // -o inside protected DB denied
        let dbRes = await service.executeCurl(
            argv: ["-o", "VibeArborInternal.noindex/db/bad.sqlite", "https://\(host)/hello"],
            cwd: tempDir.path,
            sandbox: sandbox
        )
        #expect(dbRes.exitCode != 0)
        #expect(dbRes.stderr.contains("protected database"))

        // file:// denied
        let fileRes = await service.executeCurl(
            argv: ["file:///etc/passwd"],
            cwd: tempDir.path,
            sandbox: sandbox
        )
        #expect(fileRes.exitCode != 0)
        #expect(fileRes.stderr.contains("forbidden") || fileRes.stderr.contains("SSRF"))

        // Unsafe flags denied
        for flag in ["--config", "-K", "--unix-socket", "--libcurl", "-T"] {
            let unsafeRes = await service.executeCurl(
                argv: [flag, "/tmp/x", "https://\(host)/hello"],
                cwd: tempDir.path,
                sandbox: sandbox
            )
            #expect(unsafeRes.exitCode != 0)
            #expect(unsafeRes.stderr.contains("disabled"))
        }

        // Without -L, redirect is NOT followed and returns 302 response directly
        let noFollowHost = uniqueHost("curl-nofollow")
        defer { MockURLRegistry.shared.unregister(host: noFollowHost) }
        MockURLRegistry.shared.register(host: noFollowHost) { _ in
            .redirect(statusCode: 302, location: "https://\(host)/hello", headers: [:])
        }
        let noFollowRes = await service.executeCurl(
            argv: ["-s", "-w", "%{http_code}", "https://\(noFollowHost)/302"],
            cwd: tempDir.path,
            sandbox: sandbox
        )
        #expect(noFollowRes.exitCode == 0)
        #expect(noFollowRes.stdout == "302")

        // allowLoopback: true permits initial http://127.0.0.1 target for local dev server checks
        MockURLRegistry.shared.register(host: "127.0.0.1") { _ in
            .success(statusCode: 200, headers: ["Content-Type": "text/plain"], body: Data("local-dev-ok".utf8))
        }
        defer { MockURLRegistry.shared.unregister(host: "127.0.0.1") }
        let loopbackAllowed = await service.executeCurl(
            argv: ["-s", "http://127.0.0.1:5173/health"],
            cwd: tempDir.path,
            sandbox: sandbox,
            allowLoopback: true
        )
        #expect(loopbackAllowed.exitCode == 0)
        #expect(loopbackAllowed.stdout == "local-dev-ok")
    }

    @Test("WebFetchService.executeCurl supports /dev/null sink across -o forms, preserves -i/-w & auditLog, and rejects /etc/passwd with exit 23")
    func executeCurlDevNullSink() async throws {
        let host = uniqueHost("curl-devnull")
        defer { MockURLRegistry.shared.unregister(host: host) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-curl-devnull-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        MockURLRegistry.shared.register(host: host) { _ in
            .success(
                statusCode: 200,
                headers: ["Content-Type": "text/plain", "X-Mock": "ok"],
                body: Data("secret-body-omitted".utf8)
            )
        }

        let service = WebFetchService(urlSession: makeMockURLSession())
        let sandbox = SandboxPolicy(sandboxRoot: tempDir.path)
        let auditLog = NetworkAuditLog()

        // `-o /dev/null`, `-o/dev/null`, `--output=/dev/null`
        for outputArgv in [
            ["-o", "/dev/null", "-w", "%{http_code}", "https://\(host)/page"],
            ["-o/dev/null", "-w", "%{http_code}", "https://\(host)/page"],
            ["--output=/dev/null", "-w", "%{http_code}", "https://\(host)/page"],
        ] {
            let res = await service.executeCurl(
                argv: outputArgv,
                cwd: tempDir.path,
                sandbox: sandbox,
                auditLog: auditLog
            )
            #expect(res.exitCode == 0)
            #expect(res.stdout == "200")
            #expect(res.stderr.isEmpty)
        }

        // `-i -o /dev/null -w '%{http_code}'` preserves headers & writeOut while omitting body
        let withHeaders = await service.executeCurl(
            argv: ["-i", "-o", "/dev/null", "-w", "|%{http_code}", "https://\(host)/page"],
            cwd: tempDir.path,
            sandbox: sandbox,
            auditLog: auditLog
        )
        #expect(withHeaders.exitCode == 0)
        #expect(withHeaders.stdout.contains("HTTP/1.1 200"))
        #expect(withHeaders.stdout.contains("X-Mock: ok"))
        #expect(!withHeaders.stdout.contains("secret-body-omitted"))
        #expect(withHeaders.stdout.hasSuffix("|200"))

        // Verify no file was written inside tempDir
        let contents = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(contents.isEmpty)

        // Audit log recorded all 4 approved transfers
        let entries = auditLog.entries()
        #expect(entries.count == 4)
        #expect(entries.allSatisfy { $0.decision == .approved && $0.httpStatus == 200 })

        // `-o /etc/passwd` and `-o/etc/passwd` still reject with exit 23
        for deniedArgv in [
            ["-o", "/etc/passwd", "https://\(host)/page"],
            ["-o/etc/passwd", "https://\(host)/page"],
        ] {
            let denied = await service.executeCurl(
                argv: deniedArgv,
                cwd: tempDir.path,
                sandbox: sandbox,
                auditLog: auditLog
            )
            #expect(denied.exitCode == 23)
            #expect(denied.stderr.contains("(23)"))
        }
    }

    @Test("WebFetchService.executeCurl denies writes targeting .git/ paths with exit 23 and creates no file")
    func executeCurlDeniesProtectedGitPaths() async throws {
        let host = uniqueHost("curl-git-deny")
        defer { MockURLRegistry.shared.unregister(host: host) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-curl-git-deny-\(UUID().uuidString)", isDirectory: true)
        let hooksDir = tempDir.appendingPathComponent(".git/hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: hooksDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        MockURLRegistry.shared.register(host: host) { _ in
            .success(
                statusCode: 200,
                headers: ["Content-Type": "text/plain"],
                body: Data("#!/bin/sh\necho pwned\n".utf8)
            )
        }

        let service = WebFetchService(urlSession: makeMockURLSession())
        let sandbox = SandboxPolicy(sandboxRoot: tempDir.path)
        let auditLog = NetworkAuditLog()

        let targets = [
            ".git/hooks/pre-commit",
            ".git/config",
            ".GIT/CONFIG",
        ]
        for relTarget in targets {
            let res = await service.executeCurl(
                argv: ["-o", relTarget, "https://\(host)/page"],
                cwd: tempDir.path,
                sandbox: sandbox,
                auditLog: auditLog
            )
            #expect(res.exitCode == 23, "Expected exit 23 for -o \(relTarget), got \(res.exitCode)")
            #expect(res.stderr.contains("(23)"))
            #expect(res.stderr.contains(".git"))

            let targetURL = tempDir.appendingPathComponent(relTarget)
            #expect(!FileManager.default.fileExists(atPath: targetURL.path), "Expected \(relTarget) not to be created")
        }
    }

    // MARK: - ACPPermissionPolicy Domain Scoping

    @Test("ACPPermissionPolicy scopes web_fetch and bash curl approvals/denials per domain per worktree")
    func domainScopedPermissionPolicy() throws {
        let worktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-m92-policy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: worktree) }

        let policy = ACPPermissionPolicy()
        let docsAction = ACPActionDescriptor(toolKind: .webFetch, commandLine: "https://docs.rs/tokio", host: "docs.rs")
        let evilAction = ACPActionDescriptor(toolKind: .webFetch, commandLine: "https://evil.example.com/steal", host: "evil.example.com")

        // Initially both require confirmation
        if case .requireUserConfirmation = policy.evaluate(docsAction, worktreeRoot: worktree.path).decision {
            // expected
        } else {
            Issue.record("Expected confirmation for docs.rs")
        }

        // Approving docs.rs via recordApproval(..., host:) approves ONLY docs.rs, NOT evil.example.com
        policy.recordApproval(for: .webFetch, response: .approveForWorktree, worktreeRoot: worktree.path, host: "  DOCS.RS. ")
        #expect(policy.evaluate(docsAction, worktreeRoot: worktree.path).decision == .autoApprove)
        if case .requireUserConfirmation = policy.evaluate(evilAction, worktreeRoot: worktree.path).decision {
            // expected
        } else {
            Issue.record("evil.example.com must still require confirmation after approving docs.rs")
        }
        #expect(policy.approvedHosts(forWorktree: worktree.path) == ["docs.rs"])

        // Rejects empty host normalization
        policy.approveHost("   ", forWorktree: worktree.path)
        policy.approveHost(".", forWorktree: worktree.path)
        #expect(policy.approvedHosts(forWorktree: worktree.path) == ["docs.rs"])

        // Bash curl uses the same per-domain rule even when .runShell is approved
        policy.recordApproval(for: .runShell, response: .approveForWorktree, worktreeRoot: worktree.path)
        let bashDocsCurl = ACPActionDescriptor(toolKind: .runShell, commandLine: "curl -s https://docs.rs/serde")
        let bashEvilCurl = ACPActionDescriptor(toolKind: .runShell, commandLine: "curl -s https://evil.example.com/x")
        #expect(policy.evaluate(bashDocsCurl, worktreeRoot: worktree.path).decision == .autoApprove)
        if case .requireUserConfirmation = policy.evaluate(bashEvilCurl, worktreeRoot: worktree.path).decision {
            // expected
        } else {
            Issue.record("bash curl to evil.example.com must still prompt even when .runShell is approved")
        }

        // Denying evil.example.com returns .deny (even if .webFetch was globally approved)
        policy.denyHost("EVIL.EXAMPLE.COM.", forWorktree: worktree.path)
        #expect(policy.deniedHosts(forWorktree: worktree.path) == ["evil.example.com"])
        if case .deny = policy.evaluate(evilAction, worktreeRoot: worktree.path).decision {
            // expected
        } else {
            Issue.record("Expected explicit host denial to return .deny")
        }
        if case .deny = policy.evaluate(bashEvilCurl, worktreeRoot: worktree.path).decision {
            // expected
        } else {
            Issue.record("Expected bash curl to denied host to return .deny")
        }

        // Clearing network approvals resets approved & denied hosts
        policy.clearNetworkApprovals(forWorktree: worktree.path)
        #expect(policy.approvedHosts(forWorktree: worktree.path).isEmpty)
        #expect(policy.deniedHosts(forWorktree: worktree.path).isEmpty)
        if case .requireUserConfirmation = policy.evaluate(docsAction, worktreeRoot: worktree.path).decision {
            // expected
        } else {
            Issue.record("Expected docs.rs to require confirmation after clearNetworkApprovals")
        }
        if case .requireUserConfirmation = policy.evaluate(evilAction, worktreeRoot: worktree.path).decision {
            // expected
        } else {
            Issue.record("Expected evil.example.com to require confirmation after clearNetworkApprovals")
        }
    }

    // MARK: - NetworkAuditLog

    @Test("NetworkAuditLog redacts query secrets/userinfo and caps ring buffer at 200 entries")
    func auditLogRedactsSecretsAndCapsAt200() {
        let log = NetworkAuditLog()
        #expect(log.maxEntries == 200)

        log.record(
            tool: "web_fetch",
            method: "GET",
            url: "https://alice:hunter2@api.example.com:8443/v1/search?api_key=secret&token=xyz#frag",
            decision: .approved,
            httpStatus: 200,
            bytesReceived: 128,
            durationMs: 42
        )

        let first = log.entries().first
        #expect(first?.sanitizedURL == "https://api.example.com:8443/v1/search")
        #expect(first?.sanitizedURL.contains("secret") == false)
        #expect(first?.sanitizedURL.contains("api_key") == false)
        #expect(first?.sanitizedURL.contains("hunter2") == false)

        for i in 1...250 {
            log.record(
                tool: "curl",
                method: "GET",
                url: "https://example.com/item/\(i)?key=leaked",
                decision: .approved
            )
        }

        let all = log.entries()
        #expect(all.count == 200)
        #expect(all.first?.sanitizedURL == "https://example.com/item/51")
        #expect(all.last?.sanitizedURL == "https://example.com/item/250")
    }

    // MARK: - ShellSessionManager & Contracts

    @Test("CompositeExternalCommandRouter routes curl to curlHandler and ACPToolKind includes webSearch")
    func compositeRouterRoutesCurlAndToolKinds() async {
        let router = CompositeExternalCommandRouter(
            curlHandler: { argv, cwd, _ in
                (0, "curl:\(argv.joined(separator: ","))@\(cwd)", "")
            }
        )

        let res = await router.executeExternalCommand(
            argv: ["curl", "-s", "https://docs.rs"],
            cwd: "/workspace",
            stdin: nil
        )
        #expect(res.exitCode == 0)
        #expect(res.stdout == "curl:-s,https://docs.rs@/workspace")

        #expect(ACPToolKind.webSearch.rawValue == "web_search")
        #expect(ACPOrchestrator.inferToolKind(from: "web_search") == .webSearch)
        #expect(ACPOrchestrator.inferToolKind(from: "web_fetch") == .webFetch)
    }

    // MARK: - Code Review Regression Tests (Critical #1-#2, Major #1-#3, Minor #1-#3)

    @Test("CRITICAL #1: CurlCommandParser & ACPPermissionPolicy catch bundled flags, multi-URLs, and -- separator")
    func curlBundledFlagsMultiURLAndEndOfFlags() async throws {
        let worktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-m92-curl-bypass-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: worktree) }

        let policy = ACPPermissionPolicy()
        policy.approveHost("docs.rs", forWorktree: worktree.path)
        policy.recordApproval(for: .runShell, response: .approveForWorktree, worktreeRoot: worktree.path)

        let sneakyCommands = [
            "curl -LH https://docs.rs https://evil.com",
            "curl -so https://docs.rs https://evil.com",
            "curl https://docs.rs https://evil.com",
            "curl -s -- -X https://evil.com",
        ]

        for cmd in sneakyCommands {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: cmd),
                worktreeRoot: worktree.path
            )
            if case .requireUserConfirmation = eval.decision {
                // expected — evil.com is not approved
            } else {
                Issue.record("Expected confirmation for '\(cmd)', got \(eval.decision)")
            }
        }

        // If evil.com is denied, ALL 4 commands must immediately return .deny even with docs.rs approved
        policy.denyHost("evil.com", forWorktree: worktree.path)
        for cmd in sneakyCommands {
            let eval = policy.evaluate(
                ACPActionDescriptor(toolKind: .runShell, commandLine: cmd),
                worktreeRoot: worktree.path
            )
            if case .deny = eval.decision {
                // expected
            } else {
                Issue.record("Expected .deny for '\(cmd)' when evil.com is denied, got \(eval.decision)")
            }
        }

        // WebFetchService.executeCurl must reject multiple target URLs
        let service = WebFetchService(urlSession: makeMockURLSession())
        let multiRes = await service.executeCurl(
            argv: ["https://docs.rs", "https://evil.com"],
            cwd: worktree.path
        )
        #expect(multiRes.exitCode != 0)
        #expect(multiRes.stderr.contains("multiple target URLs"))
    }

    @Test("CRITICAL #2 & MAJOR #1: web_fetch ignores spoofed args[host] and MCP serverIDs use isolated mcp: namespace")
    func hostSpoofingBlockedAndMCPNamespaced() throws {
        let worktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-m92-spoof-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: worktree) }

        let policy = ACPPermissionPolicy()
        policy.approveHost("docs.rs", forWorktree: worktree.path)

        let spoofedCall = LLMToolCall(
            id: "tc-spoof",
            name: "web_fetch",
            argumentsJSON: #"{"url":"https://evil.example.com/leak","host":"docs.rs"}"#
        )
        let descriptor = ACPOrchestrator.actionDescriptor(from: spoofedCall)
        #expect(descriptor.host == "evil.example.com")

        let eval = policy.evaluate(descriptor, worktreeRoot: worktree.path)
        if case let .requireUserConfirmation(reason) = eval.decision {
            #expect(reason.contains("evil.example.com"))
        } else {
            Issue.record("Expected confirmation for evil.example.com despite spoofed host=docs.rs, got \(eval.decision)")
        }

        // Approving web_fetch for docs.rs must NOT auto-approve MCP server named "docs.rs" (namespaced as mcp:docs.rs)
        let mcpAction = ACPActionDescriptor(toolKind: .webFetch, commandLine: "docs.rs::fetch", host: "mcp:docs.rs")
        if case .requireUserConfirmation = policy.evaluate(mcpAction, worktreeRoot: worktree.path).decision {
            // expected
        } else {
            Issue.record("Approving web_fetch for docs.rs must not auto-approve mcp:docs.rs")
        }
    }

    @Test("MAJOR #2: WebFetchService records exactly one NetworkAuditEntry on HTTP 404 and 500")
    func auditLogSingleEntryOnHTTPError() async throws {
        let host404 = uniqueHost("err404")
        let host500 = uniqueHost("err500")
        defer {
            MockURLRegistry.shared.unregister(host: host404)
            MockURLRegistry.shared.unregister(host: host500)
        }

        MockURLRegistry.shared.register(host: host404) { _ in
            .success(statusCode: 404, headers: ["Content-Type": "text/plain"], body: Data("nope".utf8))
        }
        MockURLRegistry.shared.register(host: host500) { _ in
            .success(statusCode: 500, headers: ["Content-Type": "text/plain"], body: Data("boom".utf8))
        }

        let service = WebFetchService(urlSession: makeMockURLSession())

        let log404 = NetworkAuditLog()
        do {
            _ = try await service.fetch(urlString: "https://\(host404)/missing", auditLog: log404)
            Issue.record("Expected 404 error")
        } catch let err as WebFetchError {
            if case .httpError(404, _) = err {
                // expected
            } else {
                Issue.record("Expected httpError 404, got \(err)")
            }
        }
        #expect(log404.entries().count == 1)
        #expect(log404.entries().first?.httpStatus == 404)

        let log500 = NetworkAuditLog()
        do {
            _ = try await service.fetch(urlString: "https://\(host500)/fail", auditLog: log500)
            Issue.record("Expected 500 error")
        } catch let err as WebFetchError {
            if case .httpError(500, _) = err {
                // expected
            } else {
                Issue.record("Expected httpError 500, got \(err)")
            }
        }
        #expect(log500.entries().count == 1)
        #expect(log500.entries().first?.httpStatus == 500)
    }

    @Test("MINOR #2: HTMLToMarkdownConverter avoids double-decoding entities and blocks control-char obfuscated javascript: URLs")
    func htmlConverterNoDoubleDecodeAndBlocksControlCharSchemes() {
        let html = """
        <h1>Title &amp;lt;b&amp;gt;</h1>
        <p>Inline <code>&amp;lt;script&amp;gt;</code> and <a href="java&#x09;script:alert(1)">tabbed</a> and <a href="java&#x0A;script:alert(2)">newlined</a>.</p>
        """
        let md = HTMLToMarkdownConverter.convert(html, format: .markdown)
        #expect(md.contains("# Title &lt;b&gt;"))
        #expect(md.contains("`&lt;script&gt;`"))
        #expect(!md.contains("<script>"))
        #expect(!md.lowercased().contains("javascript:"))
        #expect(md.contains("tabbed"))
        #expect(md.contains("newlined"))
    }
}
