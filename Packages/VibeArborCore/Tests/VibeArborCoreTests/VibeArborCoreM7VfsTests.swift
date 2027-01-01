import Darwin
import Foundation
import SQLite3
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore M7 VFS Bridge, Route Resolver, and Omp KV Persistence")
struct VibeArborCoreM7VfsTests {

    private func makeSandbox() throws -> (
        root: URL,
        container: AppGroupContainer,
        worktree: URL,
        ompConfig: URL,
        dbDir: URL,
        outside: URL
    ) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-m7-vfs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let container = AppGroupContainer(rootURL: root, isUsingFallback: true)
        let layout = try container.prepareDirectoryLayout()
        let worktree = layout.worktrees.appendingPathComponent("wt-demo", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let ompConfig = layout.internalRoot.appendingPathComponent("omp", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        return (root, container, worktree, ompConfig, layout.db, outside)
    }

    private func makeBridge(
        container: AppGroupContainer,
        allowedWorktreeRoots: [URL]? = nil,
        protectedDBURL: URL? = nil,
        bridgeToken: String? = nil
    ) -> OmpVfsBridge {
        let layout = container.layoutURLs()
        return OmpVfsBridge(
            appGroupContainer: container,
            ompConfigRoot: layout.internalRoot.appendingPathComponent("omp", isDirectory: true),
            allowedWorktreeRoots: allowedWorktreeRoots ?? [layout.repos, layout.worktrees],
            protectedDBURL: protectedDBURL ?? layout.db,
            bridgeToken: bridgeToken
        )
    }

    // MARK: - Token & Constant-Time Comparison

    @Test("OmpVfsBridge generates 32-byte base64url CSPRNG bridgeToken and compares in constant time")
    func bridgeTokenAndConstantTimeEquals() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let bridgeA = makeBridge(container: sandbox.container)
        let bridgeB = makeBridge(container: sandbox.container)

        #expect(bridgeA.bridgeToken != bridgeB.bridgeToken)
        // 32 random bytes base64url without '=' padding -> 43 chars
        #expect(bridgeA.bridgeToken.count == 43)
        #expect(!bridgeA.bridgeToken.contains("="))
        #expect(!bridgeA.bridgeToken.contains("+"))
        #expect(!bridgeA.bridgeToken.contains("/"))
        #expect(OmpVfsBridge.base64URLDecodeUTF8(OmpVfsBridge.base64URLEncode(Data("hello/world".utf8))) == "hello/world")

        #expect(OmpVfsBridge.constantTimeEquals("abc123", "abc123") == true)
        #expect(OmpVfsBridge.constantTimeEquals("abc123", "abc124") == false)
        #expect(OmpVfsBridge.constantTimeEquals("abc123", "abc12") == false)
        #expect(OmpVfsBridge.constantTimeEquals("", "") == true)
        #expect(bridgeA.matchesBridgeToken(bridgeA.bridgeToken) == true)
        #expect(bridgeA.matchesBridgeToken(bridgeB.bridgeToken) == false)
        #expect(bridgeA.matchesBridgeToken(nil) == false)
        #expect(bridgeA.matchesBridgeToken("") == false)
    }

    // MARK: - OmpVfsBridge Sync GET & Containment

    @Test("OmpVfsBridge sync GET supports stat/readdir/read/realpath in worktree and ompConfigRoot, and enforces 400/403/404/413")
    func syncGetReadsContainmentAndLimits() throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let bridge = makeBridge(container: sandbox.container)
        let ompRoot = try bridge.ensureOmpConfigRoot()

        // Create files in worktree and ompConfigRoot
        let srcDir = sandbox.worktree.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        let helloFile = srcDir.appendingPathComponent("hello.ts", isDirectory: false)
        try Data("export const x = 42;\n".utf8).write(to: helloFile)

        let ompSettings = ompRoot.appendingPathComponent("settings.json", isDirectory: false)
        try Data("{\"theme\":\"dark\"}".utf8).write(to: ompSettings)

        // 1. Sync stat, readdir, read, realpath in worktree (relative and absolute)
        let encodedRel = OmpVfsBridge.base64URLEncode(Data("src/hello.ts".utf8))
        let statRes = bridge.handleSyncGet(op: "stat", encodedPath: encodedRel, worktreeRoot: sandbox.worktree.path)
        #expect(statRes.status == 200)
        let statJSON = try #require(JSONSerialization.jsonObject(with: statRes.data) as? [String: Any])
        #expect(statJSON["kind"] as? String == "file")
        #expect(statJSON["isFile"] as? Bool == true)
        #expect(statJSON["isDirectory"] as? Bool == false)
        #expect((statJSON["size"] as? Int64) ?? Int64(statJSON["size"] as? Int ?? -1) == 21)

        let readRes = bridge.handleSyncGet(op: "read", encodedPath: encodedRel, worktreeRoot: sandbox.worktree.path)
        #expect(readRes.status == 200)
        #expect(readRes.mime == "application/json; charset=utf-8")
        let readJSON = try #require(JSONSerialization.jsonObject(with: readRes.data) as? [String: Any])
        #expect(readJSON["found"] as? Bool == true)
        #expect(readJSON["kind"] as? String == "file")
        #expect((readJSON["size"] as? Int) == 21)
        #expect(readJSON["mtimeMs"] as? Double != nil)
        #expect(readJSON["mode"] as? Int != nil)
        let readContentB64 = try #require(readJSON["contentBase64"] as? String)
        #expect(String(data: Data(base64Encoded: readContentB64) ?? Data(), encoding: .utf8) == "export const x = 42;\n")

        let encodedSrc = OmpVfsBridge.base64URLEncode(Data("src".utf8))
        let dirStatRes = bridge.handleSyncGet(op: "stat", encodedPath: encodedSrc, worktreeRoot: sandbox.worktree.path)
        #expect(dirStatRes.status == 200)
        let dirStatJSON = try #require(JSONSerialization.jsonObject(with: dirStatRes.data) as? [String: Any])
        #expect(dirStatJSON["kind"] as? String == "dir")
        #expect(dirStatJSON["isDirectory"] as? Bool == true)

        let readdirRes = bridge.handleSyncGet(op: "readdir", encodedPath: encodedSrc, worktreeRoot: sandbox.worktree.path)
        #expect(readdirRes.status == 200)
        let readdirJSON = try #require(JSONSerialization.jsonObject(with: readdirRes.data) as? [String: Any])
        #expect(readdirJSON["entries"] as? [String] == ["hello.ts"])
        let withFileTypes = try #require(readdirJSON["withFileTypes"] as? [[String: Any]])
        #expect(withFileTypes.first?["name"] as? String == "hello.ts")
        #expect(withFileTypes.first?["isFile"] as? Bool == true)

        let realpathRes = bridge.handleSyncGet(op: "realpath", encodedPath: encodedRel, worktreeRoot: sandbox.worktree.path)
        #expect(realpathRes.status == 200)
        let realpathJSON = try #require(JSONSerialization.jsonObject(with: realpathRes.data) as? [String: Any])
        #expect((realpathJSON["path"] as? String)?.hasSuffix("/src/hello.ts") == true)

        // 2. Sync read inside ompConfigRoot (including a .json file wrapped in JSON bridge envelope)
        let encodedOmp = OmpVfsBridge.base64URLEncode(Data(ompSettings.path.utf8))
        let ompRead = bridge.handleSyncGet(op: "read", encodedPath: encodedOmp, worktreeRoot: sandbox.worktree.path)
        #expect(ompRead.status == 200)
        #expect(ompRead.mime == "application/json; charset=utf-8")
        let ompReadJSON = try #require(JSONSerialization.jsonObject(with: ompRead.data) as? [String: Any])
        #expect(ompReadJSON["found"] as? Bool == true)
        #expect(ompReadJSON["kind"] as? String == "file")
        let ompContentB64 = try #require(ompReadJSON["contentBase64"] as? String)
        #expect(String(data: Data(base64Encoded: ompContentB64) ?? Data(), encoding: .utf8) == "{\"theme\":\"dark\"}")

        // Sync read on directory -> 400 EISDIR
        let dirRead = bridge.handleSyncGet(op: "read", encodedPath: encodedSrc, worktreeRoot: sandbox.worktree.path)
        #expect(dirRead.status == 400)
        let dirReadJSON = try #require(JSONSerialization.jsonObject(with: dirRead.data) as? [String: Any])
        #expect(dirReadJSON["code"] as? String == "EISDIR")

        // 3. Invalid base64url -> 400
        let badB64 = bridge.handleSyncGet(op: "read", encodedPath: "!!!not-base64url!!!", worktreeRoot: sandbox.worktree.path)
        #expect(badB64.status == 400)
        let emptyB64 = bridge.handleSyncGet(op: "read", encodedPath: "", worktreeRoot: sandbox.worktree.path)
        #expect(emptyB64.status == 400)

        // 4. ENOENT -> 404
        let missingEnc = OmpVfsBridge.base64URLEncode(Data("src/missing.ts".utf8))
        let missingRes = bridge.handleSyncGet(op: "read", encodedPath: missingEnc, worktreeRoot: sandbox.worktree.path)
        #expect(missingRes.status == 404)

        // 5. File > 1 MiB -> 413; exactly 1 MiB -> 200
        let exactOneMiB = sandbox.worktree.appendingPathComponent("exact1m.bin", isDirectory: false)
        try Data(repeating: 0x41, count: OmpVfsBridge.maxSyncReadBytes).write(to: exactOneMiB)
        let exactEnc = OmpVfsBridge.base64URLEncode(Data("exact1m.bin".utf8))
        #expect(bridge.handleSyncGet(op: "read", encodedPath: exactEnc, worktreeRoot: sandbox.worktree.path).status == 200)

        let overOneMiB = sandbox.worktree.appendingPathComponent("over1m.bin", isDirectory: false)
        try Data(repeating: 0x42, count: OmpVfsBridge.maxSyncReadBytes + 1).write(to: overOneMiB)
        let overEnc = OmpVfsBridge.base64URLEncode(Data("over1m.bin".utf8))
        #expect(bridge.handleSyncGet(op: "read", encodedPath: overEnc, worktreeRoot: sandbox.worktree.path).status == 413)

        // 6. Protected DB (`VibeArborInternal.noindex/db/` & custom protectedDBURL, including mixed-case APFS variants) -> 403
        let dbFile = sandbox.dbDir.appendingPathComponent("vibearbor.sqlite", isDirectory: false)
        try Data("sqlite".utf8).write(to: dbFile)
        let dbEnc = OmpVfsBridge.base64URLEncode(Data(dbFile.path.utf8))
        #expect(bridge.handleSyncGet(op: "read", encodedPath: dbEnc, worktreeRoot: sandbox.worktree.path).status == 403)

        let upperInternalDBPath = dbFile.path
            .replacingOccurrences(of: "/VibeArborInternal.noindex/db/", with: "/VibeArborInternal.noindex/DB/")
        let upperInternalDBEnc = OmpVfsBridge.base64URLEncode(Data(upperInternalDBPath.utf8))
        #expect(bridge.handleSyncGet(op: "read", encodedPath: upperInternalDBEnc, worktreeRoot: sandbox.worktree.path).status == 403)

        let customProtectedDB = sandbox.worktree.appendingPathComponent("custom-db", isDirectory: true)
        try FileManager.default.createDirectory(at: customProtectedDB, withIntermediateDirectories: true)
        let customSecret = customProtectedDB.appendingPathComponent("secret.db", isDirectory: false)
        try Data("secret".utf8).write(to: customSecret)
        let customBridge = makeBridge(container: sandbox.container, protectedDBURL: customProtectedDB)
        let customEnc = OmpVfsBridge.base64URLEncode(Data("custom-db/secret.db".utf8))
        #expect(customBridge.handleSyncGet(op: "read", encodedPath: customEnc, worktreeRoot: sandbox.worktree.path).status == 403)
        let customUpperEnc = OmpVfsBridge.base64URLEncode(Data("CUSTOM-DB/secret.db".utf8))
        #expect(customBridge.handleSyncGet(op: "read", encodedPath: customUpperEnc, worktreeRoot: sandbox.worktree.path).status == 403)
        #expect(customBridge.containment.isInsideProtectedDB(sandbox.worktree.appendingPathComponent("CUSTOM-DB/nonexistent.db")) == true)
        #expect(customBridge.containment.isInsideProtectedDB(URL(fileURLWithPath: "/tmp/VibeArborInternal.noindex/DB")) == true)
        #expect(customBridge.containment.isInsideProtectedDB(URL(fileURLWithPath: "/tmp/vibearborinternal.noindex/Db/foo.db")) == true)

        // 7. Symlink escape, `..` traversal, NUL bytes, outside worktree -> 403
        let outsideSecret = sandbox.outside.appendingPathComponent("secret.txt", isDirectory: false)
        try Data("top-secret".utf8).write(to: outsideSecret)
        let escapeLink = sandbox.worktree.appendingPathComponent("escape.txt", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outsideSecret)
        let escapeEnc = OmpVfsBridge.base64URLEncode(Data("escape.txt".utf8))
        #expect(bridge.handleSyncGet(op: "read", encodedPath: escapeEnc, worktreeRoot: sandbox.worktree.path).status == 403)

        let traversalEnc = OmpVfsBridge.base64URLEncode(Data("../../db/vibearbor.sqlite".utf8))
        #expect(bridge.handleSyncGet(op: "read", encodedPath: traversalEnc, worktreeRoot: sandbox.worktree.path).status == 403)

        let nulEnc = OmpVfsBridge.base64URLEncode(Data("src/hello.ts\0.png".utf8))
        #expect(bridge.handleSyncGet(op: "read", encodedPath: nulEnc, worktreeRoot: sandbox.worktree.path).status == 403)

        // 8. Disallowed worktreeRoot (outside allowedWorktreeRoots) blocks worktree access while keeping ompConfigRoot working
        let wtReadWithBadRoot = bridge.handleSyncGet(
            op: "read",
            encodedPath: encodedRel,
            worktreeRoot: sandbox.outside.path
        )
        #expect(wtReadWithBadRoot.status == 403)
        let ompReadWithBadRoot = bridge.handleSyncGet(
            op: "read",
            encodedPath: encodedOmp,
            worktreeRoot: sandbox.outside.path
        )
        #expect(ompReadWithBadRoot.status == 200)
    }

    // MARK: - OmpVfsBridge Async Ops, Permissions & Sensitive Files

    @Test("OmpVfsBridge handleAsyncOp enforces canMutateWorktree, sensitive .env guard, symlink re-check, and malformed input rejection")
    func asyncOpsAndSecurityGuards() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let bridge = makeBridge(container: sandbox.container)
        let ompRoot = try bridge.ensureOmpConfigRoot()

        // 1. Write, append, read, mkdir, rename, rm inside worktree when canMutateWorktree == true
        let writeRes = await bridge.handleAsyncOp(
            [
                "op": "write",
                "path": "nested/note.txt",
                "contentBase64": Data("line1\n".utf8).base64EncodedString(),
            ],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(writeRes["ok"] as? Bool == true)

        // Absolute path write to a non-existent nested file inside worktree (handles /var <-> /private/var)
        let absNewFile = sandbox.worktree.appendingPathComponent("abs-dir/file.txt").path
        let absWriteRes = await bridge.handleAsyncOp(
            [
                "op": "write",
                "path": absNewFile,
                "contentBase64": Data("abs".utf8).base64EncodedString(),
            ],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(absWriteRes["ok"] as? Bool == true)

        let appendRes = await bridge.handleAsyncOp(
            [
                "op": "append",
                "path": "nested/note.txt",
                "contentBase64": Data("line2\n".utf8).base64EncodedString(),
            ],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(appendRes["ok"] as? Bool == true)

        let readRes = await bridge.handleAsyncOp(
            ["op": "read", "path": "nested/note.txt"],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(readRes["ok"] as? Bool == true)
        let readB64 = try #require(readRes["contentBase64"] as? String)
        #expect(String(data: Data(base64Encoded: readB64) ?? Data(), encoding: .utf8) == "line1\nline2\n")

        let mkdirRes = await bridge.handleAsyncOp(
            ["op": "mkdir", "path": "nested/sub/deep", "recursive": true],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(mkdirRes["ok"] as? Bool == true)

        let renameRes = await bridge.handleAsyncOp(
            ["op": "rename", "path": "nested/note.txt", "newPath": "nested/sub/deep/renamed.txt"],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(renameRes["ok"] as? Bool == true)

        let rmRes = await bridge.handleAsyncOp(
            ["op": "rm", "path": "nested", "recursive": true],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(rmRes["ok"] as? Bool == true)

        // 2. canMutateWorktree == false -> EACCES on worktree write, while ompConfigRoot write still succeeds
        let blockedWrite = await bridge.handleAsyncOp(
            [
                "op": "write",
                "path": "blocked.txt",
                "contentBase64": Data("nope".utf8).base64EncodedString(),
            ],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: false
        )
        #expect(blockedWrite["ok"] as? Bool == false)
        #expect(blockedWrite["code"] as? String == "EACCES")
        #expect(blockedWrite["denied"] as? Bool == true)

        let ompWritePath = ompRoot.appendingPathComponent("sessions/state.json").path
        let allowedOmpWrite = await bridge.handleAsyncOp(
            [
                "op": "write",
                "path": ompWritePath,
                "contentBase64": Data("{\"ok\":true}".utf8).base64EncodedString(),
            ],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: false
        )
        #expect(allowedOmpWrite["ok"] as? Bool == true)

        // 3. Sensitive files (.env, .pem, .key, id_ed25519, id_rsa) blocked cleanly
        let envFile = sandbox.worktree.appendingPathComponent(".env", isDirectory: false)
        try Data("API_KEY=secret".utf8).write(to: envFile)

        for sensitivePath in [".env", ".env.production", "certs/server.pem", "certs/priv.key", "id_ed25519", "id_rsa"] {
            let res = await bridge.handleAsyncOp(
                [
                    "op": "write",
                    "path": sensitivePath,
                    "contentBase64": Data("x".utf8).base64EncodedString(),
                ],
                worktreeRoot: sandbox.worktree.path,
                canMutateWorktree: true
            )
            #expect(res["ok"] as? Bool == false, "Expected sensitive file \(sensitivePath) to be denied")
            #expect(res["denied"] as? Bool == true)
            #expect(res["code"] as? String == "EACCES")
        }

        let syncEnvRead = bridge.handleSyncGet(
            op: "read",
            encodedPath: OmpVfsBridge.base64URLEncode(Data(".env".utf8)),
            worktreeRoot: sandbox.worktree.path
        )
        #expect(syncEnvRead.status == 403)

        // 4. Malformed contentBase64 / missing fields rejected cleanly
        let malformedB64 = await bridge.handleAsyncOp(
            [
                "op": "write",
                "path": "good.txt",
                "contentBase64": "not*valid*base64!",
            ],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(malformedB64["ok"] as? Bool == false)
        #expect(malformedB64["code"] as? String == "EINVAL")

        let missingFields = await bridge.handleAsyncOp(
            ["op": "rename", "path": "good.txt"],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(missingFields["ok"] as? Bool == false)
        #expect(missingFields["code"] as? String == "EINVAL")

        // 5. Protected DB & escaping symlink write denied
        let dbWrite = await bridge.handleAsyncOp(
            [
                "op": "write",
                "path": sandbox.dbDir.appendingPathComponent("hack.sqlite").path,
                "contentBase64": Data("x".utf8).base64EncodedString(),
            ],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(dbWrite["ok"] as? Bool == false)
        #expect(dbWrite["denied"] as? Bool == true)

        let symlinkDir = sandbox.worktree.appendingPathComponent("dir-escape", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: sandbox.outside)
        let escapeWrite = await bridge.handleAsyncOp(
            [
                "op": "write",
                "path": "dir-escape/pwn.txt",
                "contentBase64": Data("pwn".utf8).base64EncodedString(),
            ],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(escapeWrite["ok"] as? Bool == false)
        #expect(escapeWrite["denied"] as? Bool == true)
    }

    // MARK: - Hydration Payload

    @Test("OmpVfsBridge.buildHydrationPayload hydrates ompConfigRoot + repo configs, excludes caches, and caps at 2000 entries")
    func hydrationPayloadRulesAndCaps() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let bridge = makeBridge(container: sandbox.container)
        let ompRoot = try bridge.ensureOmpConfigRoot()

        // ompConfigRoot files: small .json hydrated, >256 KiB .json metadata-only (no contentBase64)
        try Data("{\"model\":\"sonnet\"}".utf8).write(to: ompRoot.appendingPathComponent("config.json"))
        try Data(repeating: 0x61, count: OmpVfsBridge.maxHydratedConfigBytes + 10)
            .write(to: ompRoot.appendingPathComponent("large.json"))

        // Repo small config files
        try Data("# Agents".utf8).write(to: sandbox.worktree.appendingPathComponent("AGENTS.md"))
        try Data("{\"name\":\"app\"}".utf8).write(to: sandbox.worktree.appendingPathComponent("package.json"))
        let dotOmp = sandbox.worktree.appendingPathComponent(".omp", isDirectory: true)
        try FileManager.default.createDirectory(at: dotOmp, withIntermediateDirectories: true)
        try Data("prompt: test\n".utf8).write(to: dotOmp.appendingPathComponent("system.md"))

        // Excluded directories
        for excludedRel in ["node_modules/pkg/index.js", ".git/objects/aa/bbcc", "build/out.txt", "DerivedData/tmp.txt", ".build/debug.txt"] {
            let url = sandbox.worktree.appendingPathComponent(excludedRel, isDirectory: false)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("ignored".utf8).write(to: url)
        }

        // Sensitive .env must never hydrate contentBase64
        try Data("SECRET=1".utf8).write(to: sandbox.worktree.appendingPathComponent(".env"))

        // >2000 regular files to verify hard cap at 2000 entries
        let bulkDir = sandbox.worktree.appendingPathComponent("bulk", isDirectory: true)
        try FileManager.default.createDirectory(at: bulkDir, withIntermediateDirectories: true)
        for i in 0..<2_050 {
            let f = bulkDir.appendingPathComponent("f\(i).txt", isDirectory: false)
            FileManager.default.createFile(atPath: f.path, contents: Data("x".utf8))
        }

        let payload = await bridge.buildHydrationPayload(worktreeRoot: sandbox.worktree.path)
        #expect(payload["bridgeToken"] as? String == bridge.bridgeToken)
        #expect((payload["ompConfigRoot"] as? String) == ompRoot.path)

        let entries = try #require(payload["entries"] as? [[String: Any]])
        #expect(entries.count <= OmpVfsBridge.maxHydratedEntries)
        #expect(entries.count == OmpVfsBridge.maxHydratedEntries)

        let byRel = Dictionary(uniqueKeysWithValues: entries.compactMap { entry -> (String, [String: Any])? in
            guard let rel = entry["relativePath"] as? String else { return nil }
            return (rel, entry)
        })

        // Priority configs hydrated with contentBase64
        #expect(byRel["config.json"]?["contentBase64"] as? String == Data("{\"model\":\"sonnet\"}".utf8).base64EncodedString())
        #expect(byRel["large.json"] != nil)
        #expect(byRel["large.json"]?["contentBase64"] == nil)
        #expect(byRel["AGENTS.md"]?["contentBase64"] as? String == Data("# Agents".utf8).base64EncodedString())
        #expect(byRel["package.json"]?["contentBase64"] as? String == Data("{\"name\":\"app\"}".utf8).base64EncodedString())
        #expect(byRel[".omp/system.md"]?["contentBase64"] as? String == Data("prompt: test\n".utf8).base64EncodedString())

        // Excluded directories absent
        let allPaths = entries.compactMap { $0["relativePath"] as? String }
        #expect(!allPaths.contains { $0.contains("node_modules") })
        #expect(!allPaths.contains { $0.contains(".git/objects") })
        #expect(!allPaths.contains { $0.hasPrefix("build/") || $0 == "build" })
        #expect(!allPaths.contains { $0.hasPrefix("DerivedData/") || $0 == "DerivedData" })
        #expect(!allPaths.contains { $0.hasPrefix(".build/") || $0 == ".build" })
        #expect(byRel[".env"]?["contentBase64"] == nil)
    }

    // MARK: - OmpBridgeRouteResolver

    @Test("OmpBridgeRouteResolver validates VFS + VCS GET routes with token and rejects bad method/token/query/traversal")
    func bridgeRouteResolverValidation() {
        let token = OmpVfsBridge.generateBridgeToken()

        for op in ["stat", "readdir", "read", "realpath"] {
            var req = URLRequest(url: URL(string: "vibearbor-omp://local/_va_bridge/vfs/\(op)")!)
            req.httpMethod = "GET"
            req.setValue(token, forHTTPHeaderField: OmpBridgeRouteResolver.bridgeTokenHeader)
            #expect(OmpBridgeRouteResolver.resolve(request: req, expectedToken: token) == .matched(.vfs(op: op)))
        }

        var vcsReq = URLRequest(url: URL(string: "vibearbor-omp://local/_va_bridge/vcs/snapshot")!)
        vcsReq.httpMethod = "GET"
        vcsReq.setValue(token, forHTTPHeaderField: OmpBridgeRouteResolver.bridgeTokenHeader)
        #expect(OmpBridgeRouteResolver.resolve(request: vcsReq, expectedToken: token) == .matched(.vcsSnapshot))

        // Missing / wrong token -> 403
        let missingTokenReq = URLRequest(url: URL(string: "vibearbor-omp://local/_va_bridge/vfs/stat")!)
        if case let .rejected(status, _) = OmpBridgeRouteResolver.resolve(request: missingTokenReq, expectedToken: token) {
            #expect(status == 403)
        } else {
            Issue.record("Expected 403 for missing bridge token")
        }

        var wrongTokenReq = URLRequest(url: URL(string: "vibearbor-omp://local/_va_bridge/vfs/stat")!)
        wrongTokenReq.setValue("wrong-token", forHTTPHeaderField: OmpBridgeRouteResolver.bridgeTokenHeader)
        if case let .rejected(status, _) = OmpBridgeRouteResolver.resolve(request: wrongTokenReq, expectedToken: token) {
            #expect(status == 403)
        } else {
            Issue.record("Expected 403 for wrong bridge token")
        }

        // Non-GET -> 405
        for method in ["POST", "PUT", "DELETE", "PATCH"] {
            var badMethodReq = URLRequest(url: URL(string: "vibearbor-omp://local/_va_bridge/vfs/stat")!)
            badMethodReq.httpMethod = method
            badMethodReq.setValue(token, forHTTPHeaderField: OmpBridgeRouteResolver.bridgeTokenHeader)
            if case let .rejected(status, _) = OmpBridgeRouteResolver.resolve(request: badMethodReq, expectedToken: token) {
                #expect(status == 405)
            } else {
                Issue.record("Expected 405 for HTTP method \(method)")
            }
        }

        // Query, fragment, port, user, traversal, unknown op
        let badURLs = [
            "vibearbor-omp://local/_va_bridge/vfs/stat?path=/etc/passwd",
            "vibearbor-omp://local/_va_bridge/vfs/stat#frag",
            "vibearbor-omp://local:8443/_va_bridge/vfs/stat",
            "vibearbor-omp://user@local/_va_bridge/vfs/stat",
            "vibearbor-omp://local/_va_bridge/vfs/../vcs/snapshot",
            "vibearbor-omp://local/_va_bridge/vfs/%2e%2e/vcs/snapshot",
            "vibearbor-omp://local/_va_bridge/vfs/write",
            "vibearbor-omp://local/_va_bridge/unknown/route",
        ]
        for raw in badURLs {
            var req = URLRequest(url: URL(string: raw)!)
            req.httpMethod = "GET"
            req.setValue(token, forHTTPHeaderField: OmpBridgeRouteResolver.bridgeTokenHeader)
            if case .rejected = OmpBridgeRouteResolver.resolve(request: req, expectedToken: token) {
                // expected
            } else {
                Issue.record("Expected rejection for \(raw)")
            }
        }
    }

    // MARK: - VibeArborDatabase omp_kv

    @Test("VibeArborDatabase omp_kv supports insert, overwrite, get, delete, namespace-scoped and full loadAllOmpKV")
    func databaseOmpKVCrud() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let db = try VibeArborDatabase(appGroupContainer: sandbox.container)

        #expect(try await db.getOmpKV(namespace: "settings", key: "theme") == nil)
        #expect(try await db.loadAllOmpKV(namespace: "settings").isEmpty)
        #expect(try await db.loadAllOmpKV().isEmpty)

        let t1 = Date(timeIntervalSince1970: 1_760_000_000)
        try await db.upsertOmpKV(namespace: "settings", key: "theme", valueJSON: "\"light\"", updatedAt: t1)
        try await db.upsertOmpKV(namespace: "settings", key: "fontSize", valueJSON: "14", updatedAt: t1)
        try await db.upsertOmpKV(namespace: "sessions", key: "lastId", valueJSON: "\"sess-1\"", updatedAt: t1)

        #expect(try await db.getOmpKV(namespace: "settings", key: "theme") == "\"light\"")

        // Overwrite existing key
        let t2 = Date(timeIntervalSince1970: 1_760_000_010)
        try await db.upsertOmpKV(namespace: "settings", key: "theme", valueJSON: "\"dark\"", updatedAt: t2)
        #expect(try await db.getOmpKV(namespace: "settings", key: "theme") == "\"dark\"")

        // Namespace-scoped load
        let settings = try await db.loadAllOmpKV(namespace: "settings")
        #expect(settings == ["theme": "\"dark\"", "fontSize": "14"])

        // Full load across namespaces
        let allKV = try await db.loadAllOmpKV()
        #expect(allKV == [
            "settings": ["theme": "\"dark\"", "fontSize": "14"],
            "sessions": ["lastId": "\"sess-1\""],
        ])

        // Delete one key
        try await db.deleteOmpKV(namespace: "settings", key: "fontSize")
        #expect(try await db.getOmpKV(namespace: "settings", key: "fontSize") == nil)
        #expect(try await db.loadAllOmpKV(namespace: "settings") == ["theme": "\"dark\""])

        // Reopen database from same file to verify persistence & v2 migration idempotency
        await db.close()
        let reopened = try VibeArborDatabase(appGroupContainer: sandbox.container)
        #expect(try await reopened.loadAllOmpKV() == [
            "settings": ["theme": "\"dark\""],
            "sessions": ["lastId": "\"sess-1\""],
        ])
    }

    // MARK: - M7.1 Fix-B Regression Tests

    @Test("performAsyncRm unlinks an in-root symlink without deleting its target, and denies symlinks inside protectedDBURL")
    func asyncRmUnlinksSymlinkWithoutDeletingTarget() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let customProtectedDB = sandbox.worktree.appendingPathComponent("custom-db", isDirectory: true)
        try FileManager.default.createDirectory(at: customProtectedDB, withIntermediateDirectories: true)
        let dbTarget = sandbox.worktree.appendingPathComponent("db-target.txt", isDirectory: false)
        try Data("keep-me".utf8).write(to: dbTarget)
        let dbSymlink = customProtectedDB.appendingPathComponent("link-in-db", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: dbSymlink, withDestinationURL: dbTarget)

        let bridge = makeBridge(container: sandbox.container, protectedDBURL: customProtectedDB)

        // 1. In-root symlink to file: rm removes symlink, target file stays intact
        let targetFile = sandbox.worktree.appendingPathComponent("real-file.txt", isDirectory: false)
        try Data("important-data".utf8).write(to: targetFile)
        let linkFile = sandbox.worktree.appendingPathComponent("link-to-file.txt", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: linkFile, withDestinationURL: targetFile)

        // readdir withFileTypes reports isSymbolicLink == true for in-root symlink
        let rootReaddirRes = bridge.handleSyncGet(
            op: "readdir",
            encodedPath: OmpVfsBridge.base64URLEncode(Data(".".utf8)),
            worktreeRoot: sandbox.worktree.path
        )
        #expect(rootReaddirRes.status == 200)
        let rootReaddirJSON = try #require(JSONSerialization.jsonObject(with: rootReaddirRes.data) as? [String: Any])
        let rootWithFileTypes = try #require(rootReaddirJSON["withFileTypes"] as? [[String: Any]])
        let linkEntry = try #require(rootWithFileTypes.first { ($0["name"] as? String) == "link-to-file.txt" })
        #expect(linkEntry["isSymbolicLink"] as? Bool == true)

        let rmLinkRes = await bridge.handleAsyncOp(
            ["op": "rm", "path": "link-to-file.txt"],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(rmLinkRes["ok"] as? Bool == true)
        var lst = stat()
        #expect(lstat(linkFile.path, &lst) != 0)
        #expect(FileManager.default.fileExists(atPath: targetFile.path) == true)
        #expect(try String(contentsOf: targetFile, encoding: .utf8) == "important-data")

        // 2. In-root symlink to directory: rm (even recursive=true) unlinks symlink without deleting directory contents
        let targetDir = sandbox.worktree.appendingPathComponent("real-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let innerFile = targetDir.appendingPathComponent("keep.txt", isDirectory: false)
        try Data("keep".utf8).write(to: innerFile)
        let linkDir = sandbox.worktree.appendingPathComponent("link-to-dir", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: targetDir)

        let rmDirLinkRes = await bridge.handleAsyncOp(
            ["op": "rm", "path": "link-to-dir", "recursive": true],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(rmDirLinkRes["ok"] as? Bool == true)
        #expect(lstat(linkDir.path, &lst) != 0)
        #expect(FileManager.default.fileExists(atPath: innerFile.path) == true)

        // 3. Symlink inside protectedDBURL is denied
        let rmProtectedRes = await bridge.handleAsyncOp(
            ["op": "rm", "path": "CUSTOM-DB/link-in-db"],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(rmProtectedRes["ok"] as? Bool == false)
        #expect(rmProtectedRes["code"] as? String == "EACCES")
        #expect(lstat(dbSymlink.path, &lst) == 0)
    }

    @Test("performAsyncWrite returns EISDIR for directories and EFBIG when exceeding 16 MiB cap")
    func asyncWriteDirectoryAndSizeCap() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let bridge = makeBridge(container: sandbox.container)
        let existingDir = sandbox.worktree.appendingPathComponent("existing-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: existingDir, withIntermediateDirectories: true)

        let writeToDir = await bridge.handleAsyncOp(
            [
                "op": "write",
                "path": "existing-dir",
                "contentBase64": Data("abc".utf8).base64EncodedString(),
            ],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(writeToDir["ok"] as? Bool == false)
        #expect(writeToDir["code"] as? String == "EISDIR")

        let oversizedData = Data(repeating: 0x41, count: OmpVfsBridge.maxAsyncWriteBytes + 1)
        let writeOversized = await bridge.handleAsyncOp(
            [
                "op": "write",
                "path": "too-big.bin",
                "contentBase64": oversizedData.base64EncodedString(),
            ],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(writeOversized["ok"] as? Bool == false)
        #expect(writeOversized["code"] as? String == "EFBIG")
    }

    @Test("OmpStaticAssetResolver rejects legacy omp-ios-m7.bundle.js while allowing static OmpRuntime assets")
    func staticAssetResolverRejectsLegacyM7BundleAndAllowsStaticAssets() {
        let legacyM7URL = URL(string: "vibearbor-omp://local/omp-ios-m7.bundle.js")!
        #expect(OmpStaticAssetResolver.resolveFilename(for: legacyM7URL) == nil)

        let indexURL = URL(string: "vibearbor-omp://local/index.html")!
        let resolvedIndex = OmpStaticAssetResolver.resolveFilename(for: indexURL)
        #expect(resolvedIndex?.filename == "index.html")
        #expect(resolvedIndex?.mimeType == "text/html; charset=utf-8")

        let bundleURL = URL(string: "vibearbor-omp://local/omp-ios.bundle.js")!
        let resolvedBundle = OmpStaticAssetResolver.resolveFilename(for: bundleURL)
        #expect(resolvedBundle?.filename == "omp-ios.bundle.js")
        #expect(resolvedBundle?.mimeType == "text/javascript; charset=utf-8")

        let wasmURL = URL(string: "vibearbor-omp://local/pi_natives.wasm32-wasip1.wasm")!
        let resolvedWasm = OmpStaticAssetResolver.resolveFilename(for: wasmURL)
        #expect(resolvedWasm?.filename == "pi_natives.wasm32-wasip1.wasm")
        #expect(resolvedWasm?.mimeType == "application/wasm")

        let unknownURL = URL(string: "vibearbor-omp://local/omp-ios-m8.bundle.js")!
        #expect(OmpStaticAssetResolver.resolveFilename(for: unknownURL) == nil)
    }

    @Test("VibeArborDatabase upgrades pre-existing v1 schema without omp_kv to v2 while preserving existing v1 tables and rows")
    func databaseUpgradesV1ToV2PreservingRows() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let dbURL = sandbox.dbDir.appendingPathComponent("vibearbor.sqlite", isDirectory: false)
        let projectID = UUID()
        let createdAt = Date(timeIntervalSince1970: 1_750_000_000)

        // Seed a v1 SQLite database manually (schema_migrations = 1, projects table + row, NO omp_kv).
        var rawDB: OpaquePointer?
        let openRC = sqlite3_open_v2(dbURL.path, &rawDB, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil)
        #expect(openRC == SQLITE_OK)
        let handle = try #require(rawDB)

        let seedSQL = """
            CREATE TABLE schema_migrations (
                version INTEGER PRIMARY KEY,
                applied_at REAL NOT NULL
            );
            INSERT INTO schema_migrations (version, applied_at) VALUES (1, \(createdAt.timeIntervalSince1970));
            CREATE TABLE projects (
                id TEXT PRIMARY KEY NOT NULL,
                name TEXT NOT NULL,
                root_path TEXT NOT NULL,
                forge_kind TEXT NOT NULL,
                forge_base_url TEXT,
                remote_url TEXT,
                default_branch TEXT NOT NULL,
                created_at REAL NOT NULL
            );
            INSERT INTO projects (id, name, root_path, forge_kind, forge_base_url, remote_url, default_branch, created_at)
            VALUES ('\(projectID.uuidString)', 'LegacyRepo', '/tmp/legacy', 'github', NULL, NULL, 'main', \(createdAt.timeIntervalSince1970));
            """
        var errMsg: UnsafeMutablePointer<CChar>?
        let execRC = sqlite3_exec(handle, seedSQL, nil, nil, &errMsg)
        if let errMsg {
            let msg = String(cString: errMsg)
            sqlite3_free(errMsg)
            Issue.record("Failed to seed v1 database: \(msg)")
        }
        #expect(execRC == SQLITE_OK)
        sqlite3_close_v2(handle)

        // Open via VibeArborDatabase -> should migrate v1 -> v2 automatically.
        let upgradedDB = try VibeArborDatabase(appGroupContainer: sandbox.container)

        let preserved = try await upgradedDB.fetchProject(id: projectID)
        #expect(preserved?.name == "LegacyRepo")
        #expect(preserved?.rootPath == "/tmp/legacy")
        #expect(preserved?.defaultBranch == "main")

        // Verify omp_kv works on the upgraded database.
        try await upgradedDB.upsertOmpKV(namespace: "agent", key: "settings", valueJSON: "{\"v\":2}", updatedAt: createdAt)
        #expect(try await upgradedDB.getOmpKV(namespace: "agent", key: "settings") == "{\"v\":2}")
        #expect(try await upgradedDB.loadAllOmpKV() == ["agent": ["settings": "{\"v\":2}"]])
    }

    // MARK: - FIFO Session Persistence & Canonical WorktreeRoot

    @Test("OmpVfsBridge FIFO session sequence mkdir -> write(.tmp) -> rename(.jsonl) -> append(.jsonl) and canonical worktreeRoot")
    func sessionJsonlFifoAndCanonicalWorktreeRoot() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let bridge = makeBridge(container: sandbox.container)
        let ompRoot = try bridge.ensureOmpConfigRoot()
        let sessionDir = ompRoot.appendingPathComponent("agent/sessions/--wt-demo--", isDirectory: true)
        let tmpPath = sessionDir.appendingPathComponent("sess-1.jsonl.tmp", isDirectory: false).path
        let jsonlPath = sessionDir.appendingPathComponent("sess-1.jsonl", isDirectory: false).path

        let mkdirRes = await bridge.handleAsyncOp(
            ["op": "mkdir", "path": sessionDir.path, "recursive": true],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(mkdirRes["ok"] as? Bool == true)

        let headerLine = "{\"type\":\"session\",\"id\":\"sess-1\"}\n"
        let writeRes = await bridge.handleAsyncOp(
            [
                "op": "write",
                "path": tmpPath,
                "contentBase64": Data(headerLine.utf8).base64EncodedString(),
            ],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(writeRes["ok"] as? Bool == true)

        let renameRes = await bridge.handleAsyncOp(
            ["op": "rename", "path": tmpPath, "newPath": jsonlPath],
            worktreeRoot: sandbox.worktree.path,
            canMutateWorktree: true
        )
        #expect(renameRes["ok"] as? Bool == true)

        for idx in 0..<25 {
            let line = "{\"type\":\"message\",\"seq\":\(idx)}\n"
            let appendRes = await bridge.handleAsyncOp(
                [
                    "op": "append",
                    "path": jsonlPath,
                    "contentBase64": Data(line.utf8).base64EncodedString(),
                ],
                worktreeRoot: sandbox.worktree.path,
                canMutateWorktree: true
            )
            #expect(appendRes["ok"] as? Bool == true)
        }

        let finalContent = try String(contentsOfFile: jsonlPath, encoding: .utf8)
        let lines = finalContent.split(separator: "\n").map(String.init)
        #expect(lines.count == 26)
        #expect(lines.first == "{\"type\":\"session\",\"id\":\"sess-1\"}")
        for idx in 0..<25 {
            #expect(lines[idx + 1] == "{\"type\":\"message\",\"seq\":\(idx)}")
        }

        // Canonical worktreeRoot equivalence across symlink aliases (e.g. /var vs /private/var)
        let aliasWorktree = sandbox.root.appendingPathComponent("wt-alias", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: aliasWorktree, withDestinationURL: sandbox.worktree)
        let canonicalFromReal = bridge.containment.canonicalizeAllowedWorktreeRoot(sandbox.worktree.path)?.path
        let canonicalFromAlias = bridge.containment.canonicalizeAllowedWorktreeRoot(aliasWorktree.path)?.path
        #expect(canonicalFromReal != nil)
        #expect(canonicalFromReal == canonicalFromAlias)

        let payloadFromReal = await bridge.buildHydrationPayload(worktreeRoot: sandbox.worktree.path)
        let payloadFromAlias = await bridge.buildHydrationPayload(worktreeRoot: aliasWorktree.path)
        #expect(payloadFromReal["worktreeRoot"] as? String == canonicalFromReal)
        #expect(payloadFromAlias["worktreeRoot"] as? String == canonicalFromReal)
    }

    #if os(iOS)
    @Test("OmpWebKitHost serializes rapid burst of mkdir -> write(.tmp) -> rename(.jsonl) -> append(.jsonl) in strict FIFO order")
    @MainActor
    func webKitHostFifoBurstOrdering() async throws {
        let sandbox = try makeSandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }

        let bridge = makeBridge(container: sandbox.container)
        let ompRoot = try bridge.ensureOmpConfigRoot()
        let host = OmpWebKitHost(vfsBridge: bridge)
        let canonicalRoot = bridge.containment.canonicalizeAllowedWorktreeRoot(sandbox.worktree.path)?.path ?? sandbox.worktree.path
        host.currentWorktreeRootProvider = { canonicalRoot }

        let sessionDir = ompRoot.appendingPathComponent("agent/sessions/--burst--", isDirectory: true)
        let tmpPath = sessionDir.appendingPathComponent("burst.jsonl.tmp", isDirectory: false).path
        let jsonlPath = sessionDir.appendingPathComponent("burst.jsonl", isDirectory: false).path

        // Fire rapid unawaited burst without awaiting between messages
        host.handleVfsMessage(["path": sessionDir.path, "recursive": true], explicitOp: "mkdir")
        host.handleVfsMessage(
            ["path": tmpPath, "contentBase64": Data("{\"type\":\"session\",\"id\":\"burst\"}\n".utf8).base64EncodedString()],
            explicitOp: "write"
        )
        host.handleVfsMessage(["path": tmpPath, "newPath": jsonlPath], explicitOp: "rename")
        for idx in 0..<20 {
            let line = "{\"type\":\"message\",\"seq\":\(idx)}\n"
            host.handleVfsMessage(
                ["path": jsonlPath, "contentBase64": Data(line.utf8).base64EncodedString()],
                explicitOp: "append"
            )
        }

        await host.flushVfsWrites()

        let finalContent = try String(contentsOfFile: jsonlPath, encoding: .utf8)
        let lines = finalContent.split(separator: "\n").map(String.init)
        #expect(lines.count == 21)
        #expect(lines.first == "{\"type\":\"session\",\"id\":\"burst\"}")
        for idx in 0..<20 {
            #expect(lines[idx + 1] == "{\"type\":\"message\",\"seq\":\(idx)}")
        }
    }
    #endif
}
