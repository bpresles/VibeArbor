import CryptoKit
import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore M1")
struct VibeArborCoreM1Tests {

    // MARK: - Keychain & SSHKeyManager

    @Test("InMemoryKeychainStore stores, retrieves, lists by prefix, and deletes secrets")
    func inMemoryKeychainStoreCRUD() throws {
        let store = InMemoryKeychainStore()
        try store.setData(Data("secret-1".utf8), forTag: "ssh.privkey.1", requireBiometrics: true)
        try store.setData(Data("secret-2".utf8), forTag: "ssh.privkey.2", requireBiometrics: false)
        try store.setData(Data("token-1".utf8), forTag: "forge.token.1", requireBiometrics: false)

        #expect(try store.getData(forTag: "ssh.privkey.1") == Data("secret-1".utf8))
        #expect(store.requiresBiometrics(forTag: "ssh.privkey.1") == true)
        #expect(store.requiresBiometrics(forTag: "ssh.privkey.2") == false)
        #expect(try store.listTags(prefix: "ssh.privkey.") == ["ssh.privkey.1", "ssh.privkey.2"])

        try store.deleteData(forTag: "ssh.privkey.1")
        #expect(try store.getData(forTag: "ssh.privkey.1") == nil)
        #expect(try store.listTags(prefix: "ssh.privkey.") == ["ssh.privkey.2"])
    }

    @Test("SSHKeyManager generates RFC-valid Ed25519 and ECDSA P-256 keys without writing private keys to disk")
    func sshKeyManagerEd25519AndP256() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-ssh-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let keychain = InMemoryKeychainStore()
        let container = AppGroupContainer(rootURL: tempRoot, isUsingFallback: true)
        let manager = SSHKeyManager(keychain: keychain, appGroupContainer: container)

        // Ed25519
        let edMeta = try manager.generateKey(label: "iPad Pro M4", algorithm: .ed25519, requireBiometrics: true)
        #expect(edMeta.publicKeyOpenSSH.hasPrefix("ssh-ed25519 "))
        #expect(edMeta.fingerprintSHA256.hasPrefix("SHA256:"))
        #expect(!edMeta.fingerprintSHA256.hasSuffix("="))

        let edParts = edMeta.publicKeyOpenSSH.split(separator: " ")
        #expect(edParts.count >= 2)
        let edWireData = try #require(Data(base64Encoded: String(edParts[1])))
        #expect(SSHKeyManager.sha256Fingerprint(of: edWireData) == edMeta.fingerprintSHA256)

        let edPrivPEM = try #require(try manager.loadPrivateKeyPEM(for: edMeta.id))
        #expect(edPrivPEM.hasPrefix("-----BEGIN OPENSSH PRIVATE KEY-----\n"))
        #expect(edPrivPEM.contains("-----END OPENSSH PRIVATE KEY-----"))

        let edBodyB64 = edPrivPEM
            .replacingOccurrences(of: "-----BEGIN OPENSSH PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "-----END OPENSSH PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "\n", with: "")
        let edDecodedPEM = try #require(Data(base64Encoded: edBodyB64))
        #expect(edDecodedPEM.starts(with: Data("openssh-key-v1\0".utf8)))

        // ECDSA P-256
        let p256Meta = try manager.generateKey(label: "Work GitLab", algorithm: .ecdsaP256, requireBiometrics: false)
        #expect(p256Meta.publicKeyOpenSSH.hasPrefix("ecdsa-sha2-nistp256 "))
        #expect(p256Meta.fingerprintSHA256.hasPrefix("SHA256:"))

        let p256Parts = p256Meta.publicKeyOpenSSH.split(separator: " ")
        let p256WireData = try #require(Data(base64Encoded: String(p256Parts[1])))
        #expect(SSHKeyManager.sha256Fingerprint(of: p256WireData) == p256Meta.fingerprintSHA256)

        let p256PrivPEM = try #require(try manager.loadPrivateKeyPEM(for: p256Meta.id))
        #expect(p256PrivPEM.hasPrefix("-----BEGIN PRIVATE KEY-----"))
        _ = try P256.Signing.PrivateKey(pemRepresentation: p256PrivPEM)

        // Verify disk contains only metadata JSON, NEVER private key material
        let metadataFile = container.layoutURLs().db.appendingPathComponent("ssh-keys.json")
        let metadataText = try String(contentsOf: metadataFile, encoding: .utf8)
        #expect(!metadataText.contains("BEGIN OPENSSH PRIVATE KEY"))
        #expect(!metadataText.contains("BEGIN PRIVATE KEY"))
        #expect(!metadataText.contains(edPrivPEM))
        #expect(!metadataText.contains(p256PrivPEM))

        let listed = try manager.listKeys()
        #expect(listed.count == 2)

        try manager.deleteKey(id: edMeta.id)
        #expect(try manager.loadPrivateKeyPEM(for: edMeta.id) == nil)
        #expect(try manager.listKeys().map(\.id) == [p256Meta.id])
    }

    // MARK: - GitHubForgeClient

    @Test("GitHubForgeClient Device Flow handles authorization_pending, slow_down, and token retrieval")
    func githubDeviceFlowSuccessAndBackoff() async throws {
        let transport = MockHTTPTransport(handlers: [
            // 1. startDeviceFlow
            { request in
                #expect(request.url?.path == "/login/device/code")
                return Self.jsonResponse(
                    statusCode: 200,
                    url: request.url!,
                    json: [
                        "device_code": "dev-123",
                        "user_code": "ABCD-1234",
                        "verification_uri": "https://github.com/login/device",
                        "expires_in": 900,
                        "interval": 5,
                    ]
                )
            },
            // 2. poll #1 -> authorization_pending
            { request in
                #expect(request.url?.path == "/login/oauth/access_token")
                return Self.jsonResponse(
                    statusCode: 200,
                    url: request.url!,
                    json: ["error": "authorization_pending"]
                )
            },
            // 3. poll #2 -> slow_down
            { request in
                return Self.jsonResponse(
                    statusCode: 200,
                    url: request.url!,
                    json: ["error": "slow_down"]
                )
            },
            // 4. poll #3 -> access_token
            { request in
                return Self.jsonResponse(
                    statusCode: 200,
                    url: request.url!,
                    json: ["access_token": "gho_live_token_999", "token_type": "bearer"]
                )
            },
        ])

        let recordedDurations = LockedArray<Duration>()
        let client = GitHubForgeClient(transport: transport)
        let device = try await client.startDeviceFlow(clientID: "client-id-1")
        #expect(device.userCode == "ABCD-1234")
        #expect(device.deviceCode == "dev-123")

        let token = try await client.pollDeviceFlowToken(
            clientID: "client-id-1",
            deviceCode: device.deviceCode,
            intervalSeconds: device.interval,
            maxAttempts: 5,
            sleepHandler: { duration in
                recordedDurations.append(duration)
            }
        )
        #expect(token == "gho_live_token_999")
        #expect(recordedDurations.snapshot() == [.seconds(5), .seconds(10)])
    }

    @Test("GitHubForgeClient Device Flow throws on access_denied and lists/creates PRs")
    func githubDeviceFlowErrorAndPullRequests() async throws {
        let transport = MockHTTPTransport(handlers: [
            { request in
                Self.jsonResponse(
                    statusCode: 200,
                    url: request.url!,
                    json: ["error": "access_denied", "error_description": "User cancelled"]
                )
            },
            { request in
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer ghp_test")
                #expect(request.url?.path == "/repos/acme/vibearbor/pulls")
                return Self.jsonArrayResponse(
                    statusCode: 200,
                    url: request.url!,
                    json: [[
                        "id": 101,
                        "number": 42,
                        "title": "Add M1 IDE",
                        "user": ["login": "alice"],
                        "head": ["ref": "feat/m1"],
                        "base": ["ref": "main"],
                        "state": "open",
                        "html_url": "https://github.com/acme/vibearbor/pull/42",
                        "draft": false,
                    ]]
                )
            },
            { request in
                #expect(request.httpMethod == "POST")
                return Self.jsonResponse(
                    statusCode: 201,
                    url: request.url!,
                    json: [
                        "id": 102,
                        "number": 43,
                        "title": "Ship M1",
                        "user": ["login": "alice"],
                        "head": ["ref": "feat/ship"],
                        "base": ["ref": "main"],
                        "state": "open",
                        "html_url": "https://github.com/acme/vibearbor/pull/43",
                        "draft": true,
                    ]
                )
            },
        ])

        let client = GitHubForgeClient(transport: transport)
        do {
            _ = try await client.pollDeviceFlowToken(
                clientID: "cid",
                deviceCode: "dc",
                intervalSeconds: 1,
                maxAttempts: 2,
                sleepHandler: { _ in }
            )
            Issue.record("Expected ForgeError.oauthError")
        } catch let error as ForgeError {
            #expect(error == .oauthError(code: "access_denied", description: "User cancelled"))
        }

        let prs = try await client.listPullRequests(owner: "acme", repo: "vibearbor", token: "ghp_test")
        #expect(prs.count == 1)
        #expect(prs[0].number == 42)
        #expect(prs[0].sourceBranch == "feat/m1")

        let created = try await client.createPullRequest(
            owner: "acme",
            repo: "vibearbor",
            title: "Ship M1",
            head: "feat/ship",
            base: "main",
            draft: true,
            token: "ghp_test"
        )
        #expect(created.number == 43)
        #expect(created.isDraft == true)
    }

    // MARK: - GitLabForgeClient

    @Test("GitLabForgeClient validates HTTPS and supports cloud + self-hosted MRs")
    func gitlabCloudAndSelfHosted() async throws {
        // Reject insecure plaintext HTTP for public host
        do {
            _ = try GitLabForgeClient.normalizeAndValidateHostURL("http://gitlab.example.com")
            Issue.record("Expected ForgeError.insecureTransport")
        } catch let error as ForgeError {
            if case .insecureTransport = error {
                // expected
            } else {
                Issue.record("Unexpected ForgeError: \(error)")
            }
        }

        // Allow local LAN HTTP only when opted in
        let lanURL = try GitLabForgeClient.normalizeAndValidateHostURL(
            "http://192.168.1.50:8080",
            allowInsecureLocalLAN: true
        )
        #expect(lanURL.absoluteString == "http://192.168.1.50:8080")

        let transport = MockHTTPTransport(handlers: [
            { request in
                #expect(request.url?.host == "git.internal.corp")
                #expect(request.url?.path == "/api/v4/user")
                #expect(request.value(forHTTPHeaderField: "PRIVATE-TOKEN") == "glpat-123")
                return Self.jsonResponse(statusCode: 200, url: request.url!, json: ["username": "bob"])
            },
            { request in
                #expect(request.url?.path == "/api/v4/projects/team%2Fmobile/merge_requests")
                return Self.jsonArrayResponse(
                    statusCode: 200,
                    url: request.url!,
                    json: [[
                        "id": 700,
                        "iid": 19,
                        "title": "Fix iOS build",
                        "author": ["username": "bob"],
                        "source_branch": "fix/ios",
                        "target_branch": "main",
                        "state": "opened",
                        "web_url": "https://git.internal.corp/team/mobile/-/merge_requests/19",
                        "draft": false,
                    ]]
                )
            },
            { request in
                #expect(request.httpMethod == "POST")
                return Self.jsonResponse(
                    statusCode: 201,
                    url: request.url!,
                    json: [
                        "id": 701,
                        "iid": 20,
                        "title": "Add Terminal",
                        "author": ["username": "bob"],
                        "source_branch": "feat/term",
                        "target_branch": "main",
                        "state": "opened",
                        "web_url": "https://git.internal.corp/team/mobile/-/merge_requests/20",
                        "work_in_progress": true,
                    ]
                )
            },
        ])

        let client = GitLabForgeClient(transport: transport)
        let username = try await client.fetchUser(hostURL: "git.internal.corp", token: "glpat-123")
        #expect(username == "bob")

        let mrs = try await client.listMergeRequests(
            hostURL: "https://git.internal.corp",
            projectIDOrPath: "team/mobile",
            token: "glpat-123"
        )
        #expect(mrs.count == 1)
        #expect(mrs[0].number == 19)
        #expect(mrs[0].sourceBranch == "fix/ios")

        let created = try await client.createMergeRequest(
            hostURL: "https://git.internal.corp",
            projectIDOrPath: "team/mobile",
            title: "Add Terminal",
            sourceBranch: "feat/term",
            targetBranch: "main",
            token: "glpat-123"
        )
        #expect(created.number == 20)
        #expect(created.isDraft == true)
    }

    // MARK: - WorkerLifecycleStateMachine (Generation Guards & Slot Cleanup)

    @Test("WorkerLifecycleStateMachine rejects stale generation replies and idempotently releases slots")
    func workerLifecycleStateMachineGenerationGuards() {
        var machine = WorkerLifecycleStateMachine()

        // Spawn #1
        let spawn1 = machine.prepareForSpawn()
        #expect(spawn1.generation == 1)
        #expect(spawn1.previousSlotID == nil)
        #expect(machine.attachSlot("worker#1", for: spawn1.generation) == true)
        #expect(machine.markRunning(generation: spawn1.generation, runtimeVersion: "1.0", workerPID: 100, availableMemoryBytes: 512) == true)

        // Spawn #2 supersedes #1
        let spawn2 = machine.prepareForSpawn()
        #expect(spawn2.generation == 2)
        #expect(spawn2.previousSlotID == "worker#1")
        #expect(machine.attachSlot("worker#2", for: spawn2.generation) == true)

        // Stale reply or termination from generation #1 must be rejected
        #expect(machine.isActive(generation: spawn1.generation) == false)
        #expect(machine.markRunning(generation: spawn1.generation, runtimeVersion: "old", workerPID: 99, availableMemoryBytes: 1) == false)
        #expect(machine.markFailed(generation: spawn1.generation, message: "stale error") == false)
        #expect(machine.markTerminated(generation: spawn1.generation, source: "stale") == nil)
        #expect(machine.state == .connecting)
        #expect(machine.activeSlotID == "worker#2")

        // Intentional exit on generation #2 releases slot once and ignores duplicate callback
        machine.markAwaitingIntentionalExit()
        let firstTerm = machine.markTerminated(generation: spawn2.generation, source: "AppExtensionProcess.onInterruption")
        #expect(firstTerm?.releasedSlotID == "worker#2")
        #expect(firstTerm?.message.contains("host app survived intact") == true)
        #expect(machine.activeSlotID == nil)
        #expect(machine.markTerminated(generation: spawn2.generation, source: "NSXPCConnection.invalidationHandler") == nil)

        // After termination, stale ping reply for generation #2 cannot overwrite .terminated
        #expect(machine.markRunning(generation: spawn2.generation, runtimeVersion: "1.0", workerPID: 200, availableMemoryBytes: 512) == false)
        if case .terminated(let detected, _) = machine.state {
            #expect(detected == true)
        } else {
            Issue.record("Expected .terminated state")
        }
    }

    // MARK: - InternalCLIRouter & ShellSessionManager

    @Test("InternalCLIRouter handles varbor, paradev, and superset aliases and ShellSessionManager tracks cwd")
    func internalCLIAndShellSessionManager() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-cli-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let container = AppGroupContainer(rootURL: tempRoot, isUsingFallback: true)
        _ = try container.prepareDirectoryLayout()

        let keychain = InMemoryKeychainStore()
        let sshManager = SSHKeyManager(keychain: keychain, appGroupContainer: container)
        let keyMeta = try sshManager.generateKey(label: "CLI Key", algorithm: .ed25519)

        let manager = ShellSessionManager()
        let session = await manager.createSession(title: "Main", initialCwd: tempRoot.path)

        let router = InternalCLIRouter(
            appGroupContainer: container,
            sshKeyManager: sshManager,
            terminalSessionsProvider: {
                await manager.listSessions()
            }
        )

        for alias in ["varbor", "paradev", "superset"] {
            let ver = await router.execute(argv: [alias, "version"], cwd: tempRoot.path)
            #expect(ver.exitCode == 0)
            #expect(ver.stdout.contains("VibeArbor CLI"))
        }

        let sshOut = await router.execute(argv: ["varbor", "ssh", "list"], cwd: tempRoot.path)
        #expect(sshOut.exitCode == 0)
        #expect(sshOut.stdout.contains(keyMeta.fingerprintSHA256))

        let termOut = await router.execute(argv: ["paradev", "terminals", "list"], cwd: tempRoot.path)
        #expect(termOut.exitCode == 0)
        #expect(termOut.stdout.contains("Main"))

        let composite = CompositeExternalCommandRouter(internalCLIRouter: router)
        let routed = await composite.executeExternalCommand(argv: ["superset", "workspaces", "list"], cwd: tempRoot.path, stdin: nil)
        #expect(routed.exitCode == 0)
        #expect(routed.stdout.contains("Repositories"))

        // Verify ShellSessionManager updates cwd + history from attached bridge without duplicating history/prompt
        let mockBridge = MockShellBridge(nextCwd: container.layoutURLs().repos.path)
        await manager.attachBridge(mockBridge, for: session.id)
        let evalResult = await manager.evaluate(commandLine: "cd repos", in: session.id)
        #expect(evalResult.exitCode == 0)
        let updatedSession = await manager.session(for: session.id)
        #expect(updatedSession?.cwd == container.layoutURLs().repos.path)
        #expect(updatedSession?.history == ["cd repos"])
        #expect(updatedSession?.outputLines == ["$ cd repos", "ok: cd repos"])
    }

    @Test("ShellSessionManager registerSession, outputLines 500-line cap, closeSession, and pruneSessions")
    func shellSessionManagerRegisterOutputCapAndClose() async {
        let manager = ShellSessionManager()
        let fixedID = UUID()

        // registerSession inserts and updates without duplicating in listSessions()
        let first = await manager.registerSession(id: fixedID, title: "Tab 1", initialCwd: "/tmp/a")
        #expect(first.id == fixedID)
        #expect(await manager.listSessions().count == 1)

        let updated = await manager.registerSession(id: fixedID, title: "Tab 1 Renamed", initialCwd: "/tmp/b")
        #expect(updated.title == "Tab 1 Renamed")
        #expect(updated.cwd == "/tmp/b")
        #expect(await manager.listSessions().count == 1)
        #expect(await manager.listSessions().first?.title == "Tab 1 Renamed")

        // outputLines capped at ShellSessionState.maxOutputLines (500)
        for index in 0..<550 {
            await manager.recordOutput(
                command: nil,
                stdout: "line-\(index)\n",
                stderr: "",
                cwd: nil,
                for: fixedID
            )
        }
        let state = await manager.session(for: fixedID)
        #expect(state?.outputLines.count == ShellSessionState.maxOutputLines)
        #expect(state?.outputLines.first == "line-50")
        #expect(state?.outputLines.last == "line-549")

        // pruneSessions atomically removes sessions not in activeIDs while keeping active ones
        let keepID = UUID()
        let staleID = UUID()
        await manager.registerSession(id: keepID, title: "Keep", initialCwd: "/tmp/keep")
        await manager.registerSession(id: staleID, title: "Stale", initialCwd: "/tmp/stale")
        await manager.pruneSessions(keeping: [fixedID, keepID])
        #expect(await manager.session(for: fixedID) != nil)
        #expect(await manager.session(for: keepID) != nil)
        #expect(await manager.session(for: staleID) == nil)
        #expect(await manager.listSessions().map(\.id) == [fixedID, keepID])

        // closeSession returns true on existing session, false on missing session
        #expect(await manager.closeSession(id: keepID) == true)
        #expect(await manager.closeSession(id: fixedID) == true)
        #expect(await manager.closeSession(id: fixedID) == false)
        #expect(await manager.session(for: fixedID) == nil)
    }

    @Test("GitHubForgeClient Device Flow handles RFC 8628 HTTP 400 authorization_pending and slow_down")
    func githubDeviceFlowHTTP400Polling() async throws {
        let transport = MockHTTPTransport(handlers: [
            { request in
                Self.jsonResponse(
                    statusCode: 400,
                    url: request.url!,
                    json: ["error": "authorization_pending"]
                )
            },
            { request in
                Self.jsonResponse(
                    statusCode: 400,
                    url: request.url!,
                    json: ["error": "slow_down"]
                )
            },
            { request in
                Self.jsonResponse(
                    statusCode: 200,
                    url: request.url!,
                    json: ["access_token": "gho_http400_recovery"]
                )
            },
        ])

        let client = GitHubForgeClient(transport: transport)
        let slept = LockedArray<Duration>()
        let token = try await client.pollDeviceFlowToken(
            clientID: "cid",
            deviceCode: "dc",
            intervalSeconds: 5,
            maxAttempts: 4,
            sleepHandler: { duration in slept.append(duration) }
        )
        #expect(token == "gho_http400_recovery")
        #expect(slept.snapshot() == [.seconds(5), .seconds(10)])
    }

    @Test("InMemoryKeychainStore atomic overwrite preserves tag listing and updates biometrics")
    func keychainStoreOverwriteAndURLSanitizer() throws {
        let store = InMemoryKeychainStore()
        try store.setData(Data("first".utf8), forTag: "ssh.privkey.alpha", requireBiometrics: false)
        try store.setData(Data("second".utf8), forTag: "ssh.privkey.alpha", requireBiometrics: true)

        #expect(try store.getData(forTag: "ssh.privkey.alpha") == Data("second".utf8))
        #expect(store.requiresBiometrics(forTag: "ssh.privkey.alpha") == true)
        #expect(try store.listTags(prefix: "ssh.privkey.") == ["ssh.privkey.alpha"])

        let redacted = URLSanitizer.redactArguments([
            "clone",
            "https://alice:ghp_secret_123@github.com/acme/app.git",
            "/tmp/app",
        ])
        #expect(!redacted.contains("ghp_secret_123"))
        #expect(!redacted.contains("alice:"))
        #expect(redacted.contains("https://***@github.com/acme/app.git"))
    }

    @Test("WorkspacePathValidator rejects traversal and control characters")
    func workspacePathValidatorRejectsTraversal() throws {
        let baseDir = URL(fileURLWithPath: "/tmp/vibearbor-repos", isDirectory: true)
        let valid = try WorkspacePathValidator.resolveValidatedChildDirectory(
            named: "  my-repo  ",
            inside: baseDir,
            kind: "repository folder"
        )
        #expect(valid.lastPathComponent == "my-repo")
        #expect(valid.path.hasPrefix(baseDir.standardizedFileURL.path + "/"))

        for bad in ["", "   ", ".", "..", "a/b", "a\\b", "foo\0bar", "line\nbreak"] {
            #expect(throws: WorkspaceNameValidationError.self) {
                _ = try WorkspacePathValidator.resolveValidatedChildDirectory(
                    named: bad,
                    inside: baseDir,
                    kind: "repository folder"
                )
            }
        }
    }

    @Test("WorkspacePathValidator.inferRepositoryName handles SSH SCP, ssh://, HTTPS, and invalid URLs")
    func inferRepositoryName() {
        #expect(WorkspacePathValidator.inferRepositoryName(from: "git@github.com:bpresles/simulateur2027.git") == "simulateur2027")
        #expect(WorkspacePathValidator.inferRepositoryName(from: "git@github.com:simulateur2027.git") == "simulateur2027")
        #expect(WorkspacePathValidator.inferRepositoryName(from: "https://github.com/bpresles/simulateur2027.git") == "simulateur2027")
        #expect(WorkspacePathValidator.inferRepositoryName(from: "https://github.com/bpresles/simulateur2027/") == "simulateur2027")
        #expect(WorkspacePathValidator.inferRepositoryName(from: "ssh://git@gitlab.example.com:2222/team/sub/my-app.git") == "my-app")
        #expect(WorkspacePathValidator.inferRepositoryName(from: "https://github.com/") == nil)
        #expect(WorkspacePathValidator.inferRepositoryName(from: "git@github.com:") == nil)
        #expect(WorkspacePathValidator.inferRepositoryName(from: "https://example.com/..git") == nil)
        #expect(WorkspacePathValidator.inferRepositoryName(from: "https://github.com/org/%2e%2e.git") == nil)
        #expect(WorkspacePathValidator.inferRepositoryName(from: "https://github.com/org/repo%00") == nil)
        #expect(WorkspacePathValidator.inferRepositoryName(from: "https://github.com/org/my%20repo.git") == "my repo")
    }

    // MARK: - Helpers

    private static func jsonResponse(statusCode: Int, url: URL, json: [String: Any]) -> (Data, HTTPURLResponse) {
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
        return (data, response)
    }

    private static func jsonArrayResponse(statusCode: Int, url: URL, json: [[String: Any]]) -> (Data, HTTPURLResponse) {
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
        return (data, response)
    }
}

private final class MockHTTPTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

    private let lock = NSLock()
    private var handlers: [Handler]

    init(handlers: [Handler]) {
        self.handlers = handlers
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let handler = popHandler()
        guard let handler else {
            throw ForgeError.invalidResponse
        }
        return try handler(request)
    }

    private func popHandler() -> Handler? {
        lock.withLock {
            handlers.isEmpty ? nil : handlers.removeFirst()
        }
    }
}

private final class LockedArray<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Element] = []

    func append(_ value: Element) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    func snapshot() -> [Element] {
        lock.lock()
        let copy = values
        lock.unlock()
        return copy
    }
}

private struct MockShellBridge: ShellRuntimeBridge {
    let nextCwd: String

    func eval(_ commandLine: String) async -> ShellExecutionResult {
        ShellExecutionResult(exitCode: 0, stdout: "ok: \(commandLine)\n", stderr: "", updatedCwd: nextCwd)
    }

    func interrupt() async {}
    func version() async -> String { "mock-shell 1.0" }
}
