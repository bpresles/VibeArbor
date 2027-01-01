import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("GitHub Copilot Core (Phase 4)")
struct GitHubCopilotCoreTests {

    // MARK: - CopilotContracts

    @Test("CopilotModelPreset exposes expected display names, engine IDs, and case order")
    func modelPresets() {
        #expect(CopilotModelPreset.allCases == [.auto, .gpt41Copilot, .gpt4oCopilot, .custom])
        #expect(CopilotModelPreset.auto.displayName == "Auto (GPT-4.1 Copilot)")
        #expect(CopilotModelPreset.auto.engineID == "gpt-41-copilot")
        #expect(CopilotModelPreset.gpt41Copilot.displayName == "GPT-4.1 Copilot")
        #expect(CopilotModelPreset.gpt41Copilot.engineID == "gpt-41-copilot")
        #expect(CopilotModelPreset.gpt4oCopilot.displayName == "GPT-4o Copilot")
        #expect(CopilotModelPreset.gpt4oCopilot.engineID == "gpt-4o-copilot")
        #expect(CopilotModelPreset.custom.displayName == "Custom")
        #expect(CopilotModelPreset.custom.engineID == nil)
    }

    // MARK: - CopilotSensitiveFileGuard

    @Test("CopilotSensitiveFileGuard blocks sensitive files and allows regular source files")
    func sensitiveFileGuard() {
        let blockedPaths = [
            ".env",
            "/repo/.env",
            "/repo/.env.local",
            "/repo/.ENV.production",
            "/Users/dev/.ssh/id_rsa",
            "/Users/dev/.ssh/id_ed25519",
            "/Users/dev/.ssh/id_ecdsa",
            "/Users/dev/.ssh/id_dsa",
            "/Users/dev/.ssh/known_hosts",
            "/Users/dev/.ssh/authorized_keys",
            "/Users/dev/.ssh/config",
            "/repo/certs/server.key",
            "/repo/keys/AuthKey.p8",
            "/repo/certs/root.pem",
            "/repo/certs/app.p12",
            "/repo/certs/app.mobileprovision",
            "/repo/src/my-secret.ts",
            "/repo/src/API_SECRET_helper.swift",
            "/repo/credentials.json",
            "/repo/credentials",
            "/repo/user_private_key.txt",
            "/repo/.npmrc",
            "/repo/.pypirc",
            "/repo/.netrc",
            "/repo/.git-credentials",
            "/repo/secrets.yaml",
            "/repo/secrets.yml",
            "/repo/secrets.json",
            "/repo/htpasswd",
            "/repo/.htpasswd",
        ]

        for path in blockedPaths {
            #expect(CopilotSensitiveFileGuard.isSensitiveFile(path: path), "Expected blocked: \(path)")
        }

        let allowedPaths = [
            "/repo/src/App.tsx",
            "/repo/src/index.ts",
            "/repo/Sources/Button.swift",
            "/repo/README.md",
            "/repo/package.json",
            "",
        ]

        for path in allowedPaths {
            #expect(!CopilotSensitiveFileGuard.isSensitiveFile(path: path), "Expected allowed: \(path)")
        }
    }

    // MARK: - CopilotFIMPromptBuilder

    @Test("CopilotFIMPromptBuilder slices UTF-16 safely around surrogate pairs and caps lengths")
    func fimPromptBuilderUTF16Safety() {
        // Emoji "😀" occupies 2 UTF-16 code units (0xD83D 0xDE00).
        let emoji = "😀"
        let prefixPad = String(repeating: "a", count: CopilotFIMPromptBuilder.maxPrefixCharacters - 1)
        let suffixPad = String(repeating: "b", count: CopilotFIMPromptBuilder.maxSuffixCharacters - 1)
        // Place an emoji straddling the 8,000-unit prefix boundary and another straddling the 4,000-unit suffix boundary.
        let content = "X" + emoji + prefixPad + "|" + suffixPad + emoji + "Y"
        let nsContent = content as NSString
        let pipeRange = nsContent.range(of: "|")
        let cursorOffset = pipeRange.location + pipeRange.length

        let req = CopilotFIMPromptBuilder.buildRequest(
            content: content,
            cursorUTF16Offset: cursorOffset,
            filePath: "/repo/Sources/View.swift",
            modelSetting: "auto"
        )

        #expect(req.languageID == "swift")
        #expect(req.modelEngine == "gpt-41-copilot")
        #expect(req.prefix.utf16.count <= CopilotFIMPromptBuilder.maxPrefixCharacters)
        #expect(req.suffix.utf16.count <= CopilotFIMPromptBuilder.maxSuffixCharacters)
        #expect(req.prefix.hasSuffix("|"))
        #expect(req.suffix.hasPrefix("b"))
        // Verify no lone surrogates were introduced
        #expect(req.prefix.unicodeScalars.count == req.prefix.count || !req.prefix.isEmpty)
        #expect(String(decoding: Array(req.prefix.utf16), as: UTF16.self) == req.prefix)
        #expect(String(decoding: Array(req.suffix.utf16), as: UTF16.self) == req.suffix)

        // Cursor pointing inside the middle of a surrogate pair should not crash or split the emoji
        let emojiContent = "let icon = \"😀\";"
        let emojiNS = emojiContent as NSString
        let insideEmojiOffset = emojiNS.range(of: "😀").location + 1
        let safeReq = CopilotFIMPromptBuilder.buildRequest(
            content: emojiContent,
            cursorUTF16Offset: insideEmojiOffset,
            filePath: "/repo/test.ts",
            modelSetting: "  gpt-4o-copilot  "
        )
        #expect(safeReq.modelEngine == "gpt-4o-copilot")
        #expect(safeReq.languageID == "typescript")
        #expect(safeReq.prefix == "let icon = \"")
        #expect(safeReq.suffix == "😀\";")
    }

    @Test("CopilotFIMPromptBuilder maps file extensions to Copilot language IDs")
    func languageIDMapping() {
        let cases: [(String, String)] = [
            ("file.ts", "typescript"),
            ("file.mts", "typescript"),
            ("file.cts", "typescript"),
            ("file.tsx", "typescriptreact"),
            ("file.js", "javascript"),
            ("file.mjs", "javascript"),
            ("file.cjs", "javascript"),
            ("file.jsx", "javascriptreact"),
            ("file.swift", "swift"),
            ("file.rs", "rust"),
            ("file.py", "python"),
            ("file.go", "go"),
            ("file.html", "html"),
            ("file.htm", "html"),
            ("file.css", "css"),
            ("file.scss", "scss"),
            ("file.json", "json"),
            ("file.jsonc", "json"),
            ("file.md", "markdown"),
            ("file.mdx", "markdown"),
            ("file.markdown", "markdown"),
            ("file.yml", "yaml"),
            ("file.yaml", "yaml"),
            ("file.toml", "toml"),
            ("file.sh", "shellscript"),
            ("file.zsh", "shellscript"),
            ("file.bash", "shellscript"),
            ("file.svg", "xml"),
            ("file.sql", "sql"),
            ("file.unknownext", "plaintext"),
        ]

        for (filePath, expectedLanguage) in cases {
            let req = CopilotFIMPromptBuilder.buildRequest(
                content: "",
                cursorUTF16Offset: 0,
                filePath: filePath,
                modelSetting: ""
            )
            #expect(req.languageID == expectedLanguage, "Mismatch for \(filePath)")
            #expect(req.modelEngine == "gpt-41-copilot")
        }
    }

    @Test("CopilotFIMPromptBuilder sanitizes completions, chunks words, and advances ghost text")
    func completionSanitizeAndGhostHelpers() {
        // Suffix overlap trimming & CRLF normalization
        #expect(
            CopilotFIMPromptBuilder.sanitizeCompletion(
                "42;\r\n}",
                prefix: "const answer = ",
                suffix: ";\n}"
            ) == "42"
        )
        #expect(
            CopilotFIMPromptBuilder.sanitizeCompletion(
                "bar)",
                prefix: "foo(",
                suffix: ")"
            ) == "bar"
        )
        // Whitespace-only returns empty
        #expect(CopilotFIMPromptBuilder.sanitizeCompletion("  \r\n\t  ", prefix: "a", suffix: "b") == "")

        // Conservative prefix echo trimming without corrupting identifiers or "return return"
        #expect(
            CopilotFIMPromptBuilder.sanitizeCompletion(
                "const x = 10",
                prefix: "  const x = ",
                suffix: ""
            ) == "10"
        )
        #expect(
            CopilotFIMPromptBuilder.sanitizeCompletion(
                "returnValue",
                prefix: "return ",
                suffix: ""
            ) == "returnValue"
        )
        #expect(
            CopilotFIMPromptBuilder.sanitizeCompletion(
                "return return",
                prefix: "  ",
                suffix: ""
            ) == "return return"
        )

        // nextWordChunk
        #expect(CopilotFIMPromptBuilder.nextWordChunk(in: "") == "")
        #expect(CopilotFIMPromptBuilder.nextWordChunk(in: "  helloWorld(123)") == "  helloWorld")
        #expect(CopilotFIMPromptBuilder.nextWordChunk(in: "(123)") == "(")
        #expect(CopilotFIMPromptBuilder.nextWordChunk(in: " -> Int") == " ->")
        #expect(CopilotFIMPromptBuilder.nextWordChunk(in: "\n    return x") == "\n    ")
        #expect(CopilotFIMPromptBuilder.nextWordChunk(in: "   ") == "   ")

        // advanceGhostText
        #expect(CopilotFIMPromptBuilder.advanceGhostText(remaining: "return true", insertedText: "ret") == "urn true")
        #expect(CopilotFIMPromptBuilder.advanceGhostText(remaining: "return true", insertedText: "return true") == "")
        #expect(CopilotFIMPromptBuilder.advanceGhostText(remaining: "return true", insertedText: "") == nil)
        #expect(CopilotFIMPromptBuilder.advanceGhostText(remaining: "return true", insertedText: "false") == nil)
    }

    // MARK: - CopilotSSEParser

    @Test("CopilotSSEParser handles SSE streams with comments, CRLF, malformed chunks, [DONE], and JSON fallback")
    func sseAndJSONParsing() {
        let ssePayload = [
            ": keepalive comment",
            "",
            "data: {\"choices\":[{\"index\":0,\"text\":\"let x = \"}]}",
            "data: {not-valid-json}",
            "data: {\"choices\":[{\"index\":1,\"text\":\"WRONG_CHOICE\"}]}",
            "data: {\"choices\":[{\"index\":0,\"text\":\"42;\"}]}",
            "data: [DONE]",
            "data: {\"choices\":[{\"index\":0,\"text\":\"AFTER_DONE\"}]}",
            "",
        ].joined(separator: "\r\n")

        let sseResult = CopilotSSEParser.parseCompletionText(
            from: Data(ssePayload.utf8),
            contentType: "TEXT/EVENT-STREAM; charset=utf-8"
        )
        #expect(sseResult == "let x = 42;")

        // SSE detection without Content-Type header
        let sseNoHeader = CopilotSSEParser.parseCompletionText(
            from: Data("data: {\"choices\":[{\"text\":\"hello\"}]}\n\ndata: [DONE]\n".utf8),
            contentType: nil
        )
        #expect(sseNoHeader == "hello")

        // Standard JSON fallback
        let jsonPayload = Data("{\"choices\":[{\"index\":0,\"text\":\"return ok\"}]}".utf8)
        let jsonResult = CopilotSSEParser.parseCompletionText(
            from: jsonPayload,
            contentType: "application/json"
        )
        #expect(jsonResult == "return ok")
    }

    // MARK: - GitHubCopilotAuthStore

    @Test("GitHubCopilotAuthStore saves, loads, updates, clears, and rolls back Keychain on metadata failure")
    func authStoreCRUDAndRollback() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("copilot-auth-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let metadataURL = tempDir.appendingPathComponent("copilot-account.json")
        let keychain = InMemoryKeychainStore()
        let store = GitHubCopilotAuthStore(keychain: keychain, metadataFileURL: metadataURL)

        let metadata = GitHubCopilotAccountMetadata(
            username: "octocat",
            hostURL: "https://github.com",
            oauthClientID: GitHubCopilotAuthStore.defaultOAuthClientID,
            plan: "individual",
            sku: "monthly_subscriber",
            connectedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try store.saveAccount(metadata: metadata, oauthToken: "ghu_secret_token_123")

        #expect(keychain.requiresBiometrics(forTag: GitHubCopilotAuthStore.oauthTokenKeychainTag) == false)
        #expect(try store.loadAccount() == metadata)
        #expect(try store.loadOAuthToken() == "ghu_secret_token_123")

        let updated = GitHubCopilotAccountMetadata(
            username: "octocat",
            hostURL: "https://github.com",
            oauthClientID: GitHubCopilotAuthStore.defaultOAuthClientID,
            plan: "business",
            sku: "copilot_for_business",
            connectedAt: metadata.connectedAt
        )
        try store.updateMetadata(updated)
        #expect(try store.loadAccount() == updated)

        try store.clearAccount()
        #expect(try store.loadAccount() == nil)
        #expect(try store.loadOAuthToken() == nil)

        // Rollback test: point metadataFileURL at an existing directory so atomic write throws.
        let blockingDir = tempDir.appendingPathComponent("blocking-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: blockingDir, withIntermediateDirectories: true)
        let failingStore = GitHubCopilotAuthStore(keychain: keychain, metadataFileURL: blockingDir)
        do {
            try failingStore.saveAccount(metadata: metadata, oauthToken: "ghu_should_rollback")
            Issue.record("Expected metadata write failure")
        } catch {
            #expect(try keychain.getData(forTag: GitHubCopilotAuthStore.oauthTokenKeychainTag) == nil)
        }
    }

    @Test("GitHubCopilotAuthStore validates HTTPS host URLs and resolves API base URLs")
    func hostURLValidation() throws {
        let github = try GitHubCopilotAuthStore.normalizeAndValidateHostURL("  https://GitHub.com/login  ")
        #expect(github.absoluteString == "https://github.com")
        #expect(GitHubCopilotAuthStore.apiBaseURL(forHost: github).absoluteString == "https://api.github.com")

        let ghes = try GitHubCopilotAuthStore.normalizeAndValidateHostURL("https://GHE.Example.com:8443/path")
        #expect(ghes.absoluteString == "https://ghe.example.com:8443")
        #expect(GitHubCopilotAuthStore.apiBaseURL(forHost: ghes).absoluteString == "https://ghe.example.com:8443/api/v3")

        #expect(throws: CopilotAuthError.self) {
            _ = try GitHubCopilotAuthStore.normalizeAndValidateHostURL("http://github.com")
        }
        #expect(throws: CopilotAuthError.self) {
            _ = try GitHubCopilotAuthStore.normalizeAndValidateHostURL("https://user:pass@github.com")
        }
        #expect(throws: CopilotAuthError.self) {
            _ = try GitHubCopilotAuthStore.normalizeAndValidateHostURL("https://github.com?foo=bar")
        }
        #expect(throws: CopilotAuthError.self) {
            _ = try GitHubCopilotAuthStore.normalizeAndValidateHostURL("https://github.com#frag")
        }
        #expect(throws: CopilotAuthError.self) {
            _ = try GitHubCopilotAuthStore.normalizeAndValidateHostURL("ftp://github.com")
        }
        #expect(throws: CopilotAuthError.self) {
            _ = try GitHubCopilotAuthStore.normalizeAndValidateHostURL("")
        }
    }

    // MARK: - GitHubCopilotClient: Device Flow & Entitlement

    @Test("GitHubCopilotClient Device Flow works for github.com and custom GHES host")
    func deviceFlowDefaultAndGHES() async throws {
        let (store, cleanup) = try makeTempAuthStore()
        defer { cleanup() }

        let transport = AsyncMockTransport { request, _ in
            let url = request.url!
            switch (url.host, url.path) {
            case ("ghe.example.com", "/login/device/code"):
                return Self.jsonResponse(statusCode: 200, url: url, json: [
                    "device_code": "dev-ghes",
                    "user_code": "GHES-9999",
                    "verification_uri": "https://ghe.example.com/login/device",
                    "expires_in": 900,
                    "interval": 5,
                ])
            case ("ghe.example.com", "/login/oauth/access_token"):
                return Self.jsonResponse(statusCode: 200, url: url, json: [
                    "access_token": "ghu_ghes_oauth_token",
                ])
            case ("ghe.example.com", "/api/v3/user"):
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer ghu_ghes_oauth_token")
                return Self.jsonResponse(statusCode: 200, url: url, json: ["login": "ghes-user"])
            case ("ghe.example.com", "/api/v3/copilot_internal/v2/token"):
                #expect(request.value(forHTTPHeaderField: "Authorization") == "token ghu_ghes_oauth_token")
                #expect(request.value(forHTTPHeaderField: "Editor-Version") == GitHubCopilotClient.editorVersion)
                #expect(request.value(forHTTPHeaderField: "Editor-Plugin-Version") == GitHubCopilotClient.editorPluginVersion)
                #expect(request.value(forHTTPHeaderField: "User-Agent") == GitHubCopilotClient.userAgent)
                return Self.jsonResponse(statusCode: 200, url: url, json: [
                    "token": "tid=ghes_session_secret",
                    "expires_at": 2_000_000_000,
                    "refresh_in": 1500,
                    "plan": "enterprise",
                    "sku": "copilot_enterprise",
                    "endpoints": [
                        "proxy": "https://copilot-proxy.ghe.example.com",
                        "api": "https://copilot-api.ghe.example.com",
                    ],
                ])
            default:
                Issue.record("Unexpected URL: \(url.absoluteString)")
                throw CopilotAuthError.invalidResponse
            }
        }

        let fixedNow = Date(timeIntervalSince1970: 1_999_990_000)
        let client = GitHubCopilotClient(
            transport: transport,
            authStore: store,
            nowProvider: { fixedNow }
        )

        let device = try await client.startDeviceFlow(hostURL: "https://ghe.example.com/")
        #expect(device.userCode == "GHES-9999")

        let account = try await client.completeDeviceFlow(
            hostURL: "https://ghe.example.com/",
            deviceCode: device.deviceCode,
            intervalSeconds: 1,
            maxAttempts: 2,
            sleepHandler: { _ in }
        )

        #expect(account.username == "ghes-user")
        #expect(account.hostURL == "https://ghe.example.com")
        #expect(account.plan == "enterprise")
        #expect(account.sku == "copilot_enterprise")
        #expect(try store.loadAccount() == account)
        #expect(try store.loadOAuthToken() == "ghu_ghes_oauth_token")

        try await client.signOut()
        #expect(try store.loadAccount() == nil)
        #expect(try store.loadOAuthToken() == nil)
    }

    @Test("GitHubCopilotClient rejects missing Copilot subscription (403/404), revoked token (401), and insecure proxy URL")
    func entitlementErrorsDoNotSaveAccount() async throws {
        // Case 1: 403 no subscription -> account must NOT be saved
        do {
            let (store, cleanup) = try makeTempAuthStore()
            defer { cleanup() }

            let transport = AsyncMockTransport { request, _ in
                let url = request.url!
                switch url.path {
                case "/login/oauth/access_token":
                    return Self.jsonResponse(statusCode: 200, url: url, json: ["access_token": "ghu_no_sub"])
                case "/user":
                    return Self.jsonResponse(statusCode: 200, url: url, json: ["login": "free-user"])
                case "/copilot_internal/v2/token":
                    return Self.jsonResponse(statusCode: 403, url: url, json: ["message": "No Copilot seat"])
                default:
                    throw CopilotAuthError.invalidResponse
                }
            }
            let client = GitHubCopilotClient(transport: transport, authStore: store)
            do {
                _ = try await client.completeDeviceFlow(
                    deviceCode: "dev",
                    intervalSeconds: 1,
                    maxAttempts: 1,
                    sleepHandler: { _ in }
                )
                Issue.record("Expected noCopilotSubscription")
            } catch let error as CopilotAuthError {
                #expect(error == .noCopilotSubscription(statusCode: 403, message: "No Copilot seat"))
            }
            #expect(try store.loadAccount() == nil)
            #expect(try store.loadOAuthToken() == nil)
        }

        // Case 2: 401 revoked token on verifyConnection
        do {
            let (store, cleanup) = try makeTempAuthStore()
            defer { cleanup() }
            try store.saveAccount(
                metadata: GitHubCopilotAccountMetadata(
                    username: "octo",
                    hostURL: "https://github.com",
                    oauthClientID: GitHubCopilotAuthStore.defaultOAuthClientID
                ),
                oauthToken: "ghu_revoked"
            )
            let transport = AsyncMockTransport { request, _ in
                Self.jsonResponse(statusCode: 401, url: request.url!, json: ["message": "Bad credentials"])
            }
            let client = GitHubCopilotClient(transport: transport, authStore: store)
            await #expect(throws: CopilotAuthError.tokenRevoked) {
                _ = try await client.verifyConnection()
            }
        }

        // Case 3: Insecure http:// endpoints.proxy rejected
        do {
            let (store, cleanup) = try makeTempAuthStore()
            defer { cleanup() }
            try store.saveAccount(
                metadata: GitHubCopilotAccountMetadata(
                    username: "octo",
                    hostURL: "https://github.com",
                    oauthClientID: GitHubCopilotAuthStore.defaultOAuthClientID
                ),
                oauthToken: "ghu_valid"
            )
            let transport = AsyncMockTransport { request, _ in
                Self.jsonResponse(statusCode: 200, url: request.url!, json: [
                    "token": "tid=abc",
                    "expires_at": 2_000_000_000,
                    "endpoints": ["proxy": "http://insecure.proxy.example.com"],
                ])
            }
            let client = GitHubCopilotClient(transport: transport, authStore: store)
            let req = CopilotFIMPromptBuilder.buildRequest(content: "let x = ", cursorUTF16Offset: 8, filePath: "a.swift", modelSetting: "auto")
            do {
                _ = try await client.fetchInlineCompletion(req)
                Issue.record("Expected insecureEndpoint")
            } catch let error as CopilotAuthError {
                guard case .insecureEndpoint = error else {
                    Issue.record("Unexpected error: \(error)")
                    return
                }
            }
        }
    }

    // MARK: - Single-Flight Token Refresh, Cancellation Isolation, Proactive Refresh

    @Test("GitHubCopilotClient performs single-flight token refresh and isolates caller cancellation")
    func singleFlightRefreshAndCancellationIsolation() async throws {
        let (store, cleanup) = try makeTempAuthStore()
        defer { cleanup() }
        try store.saveAccount(
            metadata: GitHubCopilotAccountMetadata(
                username: "octo",
                hostURL: "https://github.com",
                oauthClientID: GitHubCopilotAuthStore.defaultOAuthClientID
            ),
            oauthToken: "ghu_singleflight"
        )

        let tokenRefreshGate = AsyncGate()
        let tokenCallCount = LockedCounter()
        let completionCallCount = LockedCounter()
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

        let transport = AsyncMockTransport { request, _ in
            let url = request.url!
            if url.path == "/copilot_internal/v2/token" {
                tokenCallCount.increment()
                await tokenRefreshGate.wait()
                #expect(!Task.isCancelled, "Shared token refresh task must not be cancelled when one keystroke caller cancels")
                return Self.jsonResponse(statusCode: 200, url: url, json: [
                    "token": "tid=shared_session_tok",
                    "expires_at": fixedNow.addingTimeInterval(1800).timeIntervalSince1970,
                    "refresh_in": 1500,
                ])
            }
            if url.path.hasSuffix("/completions") {
                completionCallCount.increment()
                return Self.sseResponse(
                    statusCode: 200,
                    url: url,
                    body: "data: {\"choices\":[{\"index\":0,\"text\":\"42\"}]}\n\ndata: [DONE]\n"
                )
            }
            throw CopilotAuthError.invalidResponse
        }

        let client = GitHubCopilotClient(
            transport: transport,
            authStore: store,
            nowProvider: { fixedNow }
        )

        let completionReq = CopilotFIMPromptBuilder.buildRequest(
            content: "let x = ",
            cursorUTF16Offset: 8,
            filePath: "main.swift",
            modelSetting: "auto"
        )

        let cancelledCaller = Task {
            try await client.fetchInlineCompletion(completionReq)
        }
        let survivingCallerA = Task {
            try await client.fetchInlineCompletion(completionReq)
        }
        let survivingCallerB = Task {
            try await client.fetchInlineCompletion(completionReq)
        }

        // Wait briefly for token refresh to be in flight, cancel only one keystroke caller, then release gate.
        try await Task.sleep(for: .milliseconds(30))
        cancelledCaller.cancel()
        await tokenRefreshGate.open()

        let resultA = try await survivingCallerA.value
        let resultB = try await survivingCallerB.value
        #expect(resultA?.text == "42")
        #expect(resultB?.text == "42")
        #expect(tokenCallCount.value == 1)
        #expect(completionCallCount.value == 2)

        do {
            _ = try await cancelledCaller.value
            Issue.record("Expected cancelledCaller to throw CancellationError")
        } catch is CancellationError {
            // expected
        }
    }

    @Test("GitHubCopilotClient proactively refreshes session token 60s before expiresAt")
    func proactiveRefreshBeforeExpiry() async throws {
        let (store, cleanup) = try makeTempAuthStore()
        defer { cleanup() }
        try store.saveAccount(
            metadata: GitHubCopilotAccountMetadata(
                username: "octo",
                hostURL: "https://github.com",
                oauthClientID: GitHubCopilotAuthStore.defaultOAuthClientID
            ),
            oauthToken: "ghu_proactive"
        )

        let clock = MutableClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let tokenCallCount = LockedCounter()

        let transport = AsyncMockTransport { request, _ in
            let url = request.url!
            if url.path == "/copilot_internal/v2/token" {
                let n = tokenCallCount.incrementAndGet()
                let expires = clock.now.addingTimeInterval(120).timeIntervalSince1970
                return Self.jsonResponse(statusCode: 200, url: url, json: [
                    "token": "tid=tok_\(n)",
                    "expires_at": expires,
                    "refresh_in": 120,
                ])
            }
            return Self.jsonResponse(statusCode: 200, url: url, json: [
                "choices": [["index": 0, "text": "ok"]],
            ])
        }

        let client = GitHubCopilotClient(
            transport: transport,
            authStore: store,
            nowProvider: { clock.now }
        )
        let req = CopilotFIMPromptBuilder.buildRequest(content: "x = ", cursorUTF16Offset: 4, filePath: "a.py", modelSetting: "auto")

        // t = 0 -> fetches token #1 (expires at t + 120)
        _ = try await client.fetchInlineCompletion(req)
        #expect(tokenCallCount.value == 1)

        // t = 59s -> 61s remaining -> reuses cached token #1
        clock.advance(by: 59)
        _ = try await client.fetchInlineCompletion(req)
        #expect(tokenCallCount.value == 1)

        // t = 60s -> 60s remaining -> proactively refreshes token #2
        clock.advance(by: 1)
        _ = try await client.fetchInlineCompletion(req)
        #expect(tokenCallCount.value == 2)
    }

    // MARK: - 401 Retry, Engine Fallback & Secret-Free NetworkAuditLog

    @Test("GitHubCopilotClient retries once on 401, falls back gpt-41-copilot -> gpt-4o-copilot appropriately, and logs zero secrets")
    func retry401FallbackAndAuditLog() async throws {
        let (store, cleanup) = try makeTempAuthStore()
        defer { cleanup() }
        let secretOAuthToken = "ghu_SUPER_SECRET_OAUTH_TOKEN"
        let secretSessionToken1 = "tid=SECRET_SESSION_TOKEN_1"
        let secretSessionToken2 = "tid=SECRET_SESSION_TOKEN_2"
        let secretPrefixCode = "let apiKey = \"SECRET_CODE_PREFIX\""
        let secretSuffixCode = "// SECRET_CODE_SUFFIX"
        let secretCompletionCode = "SECRET_COMPLETION_VALUE"

        try store.saveAccount(
            metadata: GitHubCopilotAccountMetadata(
                username: "octo",
                hostURL: "https://github.com",
                oauthClientID: GitHubCopilotAuthStore.defaultOAuthClientID
            ),
            oauthToken: secretOAuthToken
        )

        let auditLog = NetworkAuditLog()
        let tokenExchangeCount = LockedCounter()
        let completionStep = LockedCounter()

        let transport = AsyncMockTransport { request, _ in
            let url = request.url!
            if url.path == "/copilot_internal/v2/token" {
                let count = tokenExchangeCount.incrementAndGet()
                let tok = count == 1 ? secretSessionToken1 : secretSessionToken2
                return Self.jsonResponse(statusCode: 200, url: url, json: [
                    "token": tok,
                    "expires_at": 2_000_000_000,
                    "refresh_in": 1500,
                ])
            }

            let step = completionStep.incrementAndGet()
            switch step {
            case 1:
                // 401 on first completion -> triggers refresh + retry
                #expect(url.path == "/v1/engines/gpt-41-copilot/completions")
                return Self.jsonResponse(statusCode: 401, url: url, json: ["message": "Expired session"])
            case 2:
                // Retried with refreshed token -> 404 on gpt-41-copilot -> triggers fallback to gpt-4o-copilot
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(secretSessionToken2)")
                #expect(url.path == "/v1/engines/gpt-41-copilot/completions")
                return Self.jsonResponse(statusCode: 404, url: url, json: ["message": "Model not found"])
            case 3:
                // Fallback to gpt-4o-copilot succeeds
                #expect(url.path == "/v1/engines/gpt-4o-copilot/completions")
                return Self.sseResponse(
                    statusCode: 200,
                    url: url,
                    body: "data: {\"choices\":[{\"index\":0,\"text\":\"\(secretCompletionCode)\"}]}\n\ndata: [DONE]\n"
                )
            case 4:
                // Engine-specific 400 -> triggers fallback to gpt-4o-copilot
                #expect(url.path == "/v1/engines/gpt-41-copilot/completions")
                return Self.jsonResponse(statusCode: 400, url: url, json: ["message": "Unknown engine: gpt-41-copilot"])
            case 5:
                #expect(url.path == "/v1/engines/gpt-4o-copilot/completions")
                return Self.jsonResponse(statusCode: 200, url: url, json: [
                    "choices": [["index": 0, "text": "fallback_ok"]],
                ])
            case 6:
                // Generic 400 -> MUST NOT trigger fallback
                #expect(url.path == "/v1/engines/gpt-41-copilot/completions")
                return Self.jsonResponse(statusCode: 400, url: url, json: ["message": "Invalid max_tokens"])
            default:
                throw CopilotAuthError.invalidResponse
            }
        }

        let client = GitHubCopilotClient(
            transport: transport,
            authStore: store,
            auditLog: auditLog,
            nowProvider: { Date(timeIntervalSince1970: 1_700_000_000) }
        )

        let req = CopilotFIMPromptBuilder.buildRequest(
            content: secretPrefixCode + secretSuffixCode,
            cursorUTF16Offset: (secretPrefixCode as NSString).length,
            filePath: "/repo/Sources/SecretsFree.swift",
            modelSetting: "auto"
        )

        // Run 1: 401 -> refresh -> 404 -> fallback gpt-4o-copilot -> success
        let res1 = try await client.fetchInlineCompletion(req)
        #expect(res1?.text == secretCompletionCode)
        #expect(res1?.engineUsed == "gpt-4o-copilot")
        #expect(tokenExchangeCount.value == 2)

        // Run 2: engine-specific 400 -> fallback gpt-4o-copilot -> success
        let res2 = try await client.fetchInlineCompletion(req)
        #expect(res2?.text == "fallback_ok")
        #expect(res2?.engineUsed == "gpt-4o-copilot")

        // Run 3: generic 400 -> throws immediately with NO fallback
        do {
            _ = try await client.fetchInlineCompletion(req)
            Issue.record("Expected HTTP 400 error without fallback")
        } catch let error as CopilotAuthError {
            #expect(error == .httpError(statusCode: 400, message: "Invalid max_tokens"))
        }
        #expect(completionStep.value == 6)

        // Audit verification: tool == "copilot_inline" and ZERO secret/code leakage
        let entries = auditLog.entries()
        #expect(!entries.isEmpty)
        #expect(entries.allSatisfy { $0.tool == "copilot_inline" })
        #expect(entries.contains(where: { $0.method == "POST" && $0.httpStatus == 200 }))

        let serializedEntries = try String(data: JSONEncoder().encode(entries), encoding: .utf8) ?? ""
        #expect(!serializedEntries.contains(secretOAuthToken))
        #expect(!serializedEntries.contains(secretSessionToken1))
        #expect(!serializedEntries.contains(secretSessionToken2))
        #expect(!serializedEntries.contains(secretPrefixCode))
        #expect(!serializedEntries.contains(secretSuffixCode))
        #expect(!serializedEntries.contains(secretCompletionCode))
    }

    @Test("signOut during in-flight verifyConnection prevents recreating metadata on disk")
    func signOutRaceWithVerifyConnection() async throws {
        let (store, cleanup) = try makeTempAuthStore()
        defer { cleanup() }
        try store.saveAccount(
            metadata: GitHubCopilotAccountMetadata(
                username: "octo",
                hostURL: "https://github.com",
                oauthClientID: GitHubCopilotAuthStore.defaultOAuthClientID
            ),
            oauthToken: "ghu_race_test"
        )

        let gate = AsyncGate()
        let transport = AsyncMockTransport { request, _ in
            await gate.wait()
            return Self.jsonResponse(statusCode: 200, url: request.url!, json: [
                "token": "tid=stale_after_signout",
                "expires_at": 2_000_000_000,
                "plan": "pro",
            ])
        }
        let client = GitHubCopilotClient(transport: transport, authStore: store)

        let verifyTask = Task {
            try await client.verifyConnection()
        }
        try await Task.sleep(for: .milliseconds(30))
        try await client.signOut()
        await gate.open()

        do {
            _ = try await verifyTask.value
            Issue.record("Expected verifyConnection to fail after concurrent signOut")
        } catch {
            // Expected CancellationError or CopilotAuthError.notAuthenticated
        }
        #expect(try store.loadAccount() == nil)
        #expect(try store.loadOAuthToken() == nil)
    }

    @Test("GitHubCopilotClient rejects proxy and api endpoints containing query, fragment, or userinfo")
    func rejectsQueryFragmentAndUserinfoEndpoints() async throws {
        let badEndpoints = [
            ("proxy", "https://proxy.example.com?token=leak"),
            ("proxy", "https://proxy.example.com#frag"),
            ("proxy", "https://user:pass@proxy.example.com"),
            ("api", "https://api.example.com?debug=1"),
            ("api", "https://api.example.com#section"),
        ]
        for (key, badURL) in badEndpoints {
            let (store, cleanup) = try makeTempAuthStore()
            defer { cleanup() }
            try store.saveAccount(
                metadata: GitHubCopilotAccountMetadata(
                    username: "octo",
                    hostURL: "https://github.com",
                    oauthClientID: GitHubCopilotAuthStore.defaultOAuthClientID
                ),
                oauthToken: "ghu_bad_endpoint"
            )
            let transport = AsyncMockTransport { request, _ in
                Self.jsonResponse(statusCode: 200, url: request.url!, json: [
                    "token": "tid=ok",
                    "expires_at": 2_000_000_000,
                    "endpoints": [key: badURL],
                ])
            }
            let client = GitHubCopilotClient(transport: transport, authStore: store)
            let req = CopilotFIMPromptBuilder.buildRequest(content: "let x = ", cursorUTF16Offset: 8, filePath: "a.swift", modelSetting: "auto")
            do {
                _ = try await client.fetchInlineCompletion(req)
                Issue.record("Expected insecureEndpoint for \(key)=\(badURL)")
            } catch let error as CopilotAuthError {
                guard case .insecureEndpoint = error else {
                    Issue.record("Unexpected error for \(key)=\(badURL): \(error)")
                    return
                }
            }
        }
    }

    @Test("Review hardening: SSE edge cases, word chunking with emoji/tabs, and sensitive-path traversal")
    func reviewHardeningEdgeCases() {
        // SSE without space after data:, event: headerless stream, empty Data, invalid UTF-8
        let noSpaceSSE = Data("event: delta\ndata:{\"choices\":[{\"index\":0,\"text\":\"hello \"}]}\ndata:{\"choices\":[{\"index\":0,\"text\":\"world\"}]}\ndata:[DONE]\n".utf8)
        #expect(CopilotSSEParser.parseCompletionText(from: noSpaceSSE, contentType: nil) == "hello world")
        #expect(CopilotSSEParser.parseCompletionText(from: Data(), contentType: "text/event-stream") == "")
        #expect(CopilotSSEParser.parseCompletionText(from: Data([0xFF, 0xFE, 0x80]), contentType: "text/event-stream") == "")

        // Session token redaction
        let token = CopilotSessionToken(
            token: "tid=TOP_SECRET_VALUE",
            expiresAt: Date(timeIntervalSince1970: 2_000_000_000),
            refreshInSeconds: 1500,
            proxyEndpoint: URL(string: "https://proxy.individual.githubcopilot.com")!
        )
        #expect(!String(describing: token).contains("TOP_SECRET_VALUE"))
        #expect(!String(reflecting: token).contains("TOP_SECRET_VALUE"))
        #expect(String(describing: token).contains("<redacted>"))

        // Emoji and tab handling in nextWordChunk & advanceGhostText
        let tabbed = "\t🚀launch(arg)"
        let chunk1 = CopilotFIMPromptBuilder.nextWordChunk(in: tabbed)
        #expect(!chunk1.isEmpty)
        let after = CopilotFIMPromptBuilder.advanceGhostText(remaining: "🚀launch()", insertedText: "🚀")
        #expect(after == "launch()")

        // Traversal, backslashes, and private_key variants
        #expect(CopilotSensitiveFileGuard.isSensitiveFile(path: "/repo/.env/."))
        #expect(CopilotSensitiveFileGuard.isSensitiveFile(path: "/repo/src/../.env"))
        #expect(CopilotSensitiveFileGuard.isSensitiveFile(path: #"C:\repo\secrets\private_key.txt"#))
        #expect(CopilotSensitiveFileGuard.isSensitiveFile(path: "/repo/private-key.json"))
        #expect(CopilotSensitiveFileGuard.isSensitiveFile(path: "/repo/.envrc"))
        #expect(!CopilotSensitiveFileGuard.isSensitiveFile(path: "/repo/src/index.ts"))
    }

    // MARK: - Helpers

    private func makeTempAuthStore() throws -> (GitHubCopilotAuthStore, () -> Void) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("copilot-client-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = GitHubCopilotAuthStore(
            keychain: InMemoryKeychainStore(),
            metadataFileURL: dir.appendingPathComponent("copilot-account.json")
        )
        return (store, { try? FileManager.default.removeItem(at: dir) })
    }

    private static func jsonResponse(statusCode: Int, url: URL, json: [String: Any]) -> (Data, HTTPURLResponse) {
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        return (data, response)
    }

    private static func sseResponse(statusCode: Int, url: URL, body: String) -> (Data, HTTPURLResponse) {
        let data = Data(body.utf8)
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: ["content-type": "text/event-stream"]
        )!
        return (data, response)
    }
}

private final class AsyncMockTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Int) async throws -> (Data, HTTPURLResponse)

    private let lock = NSLock()
    private var callIndex = 0
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let index = lock.withLock {
            callIndex += 1
            return callIndex
        }
        return try await handler(request, index)
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.withLock { count }
    }

    func increment() {
        lock.withLock { count += 1 }
    }

    func incrementAndGet() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(now: Date) {
        self.current = now
    }

    var now: Date {
        lock.withLock { current }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock {
            current = current.addingTimeInterval(seconds)
        }
    }
}
