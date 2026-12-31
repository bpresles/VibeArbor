import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("VibeArborCore M2-B Runtime & WASI", .jsRuntimeGate)
struct VibeArborCoreM2RuntimeTests {
    // MARK: - BunShimResolver

    @Test("BunShimResolver rewrites all known native/WASM packages and blocks .node addons")
    func shimResolverRewritesAndNativeBlocking() {
        let deps: [String: String] = [
            "esbuild": "^0.24.0",
            "@rollup/rollup-darwin-arm64": "^4.0.0",
            "@rollup/rollup-linux-x64-gnu": "^4.0.0",
            "@rollup/rollup-arm64-gnu": "^4.0.0",
            "@swc/core": "^1.7.0",
            "lightningcss": "^1.27.0",
            "@biomejs/biome": "^1.9.0",
            "better-sqlite3": "^11.0.0",
            "sqlite3": "^5.1.7",
            "pg": "^8.13.0",
            "@electric-sql/pglite": "^0.2.0",
            "zod": "^3.23.8",
            "native-addon.node": "1.0.0",
        ]

        let result = BunShimResolver.resolveDependencies(deps)
        #expect(result.resolvedPackages["esbuild-wasm"] == "^0.24.0")
        #expect(result.resolvedPackages["@rollup/wasm-node"] == "^4.0.0")
        #expect(result.resolvedPackages["@swc/wasm"] == "^1.7.0")
        #expect(result.resolvedPackages["lightningcss-wasm"] == "^1.27.0")
        #expect(result.resolvedPackages["@biomejs/wasm-nodejs"] == "^1.9.0")
        #expect(result.resolvedPackages["bun:sqlite"] == "builtin")
        #expect(result.resolvedPackages["@electric-sql/pglite"] == "^0.2.0")
        #expect(result.resolvedPackages["zod"] == "^3.23.8")
        #expect(result.blockedNativePackages == ["native-addon.node"])
        #expect(result.rewrites.count == 11)

        #expect(BunShimResolver.isBlockedNativeAddon(filename: "foo/build/Release/binding.node") == true)
        #expect(BunShimResolver.isBlockedNativeAddon(filename: "libfoo.dylib") == true)
        #expect(BunShimResolver.isBlockedNativeAddon(filename: "libfoo.so") == true)
        #expect(BunShimResolver.isBlockedNativeAddon(filename: "libfoo.so.1") == true)
        #expect(BunShimResolver.isBlockedNativeAddon(filename: "libfoo.so.1.2") == true)
        #expect(BunShimResolver.isBlockedNativeAddon(filename: "foo.so.js") == false)
        #expect(BunShimResolver.isBlockedNativeAddon(filename: "foo.so.1.js") == false)
        #expect(BunShimResolver.isBlockedNativeAddon(filename: "addon.dll") == true)
        #expect(BunShimResolver.isBlockedNativeAddon(filename: "/System/Library/Frameworks/Security.framework/Security") == false)
        #expect(BunShimResolver.isBlockedNativeAddon(filename: "/usr/lib/libSystem.B.dylib") == true)
        #expect(BunShimResolver.nativeAddonErrorMessage(for: "binding.node").contains("Blocked native binary addon"))
        #expect(!BunShimResolver.nativeAddonErrorMessage(for: "binding.node").contains("App Store"))
        #expect(!BunShimResolver.nativeAddonErrorMessage(for: "binding.node").contains("2.5.2"))
        #expect(!VibeArborJSRuntime.runtimeVersion.contains("JavaScriptCore"))
        #expect(!VibeArborJSRuntime.runtimeVersion.contains("SQLite3"))
        #expect(!OmpMCPClient.stdioUnavailableMessage.contains("App Store"))
        #expect(!OmpMCPClient.stdioUnavailableMessage.contains("2.5.2"))
    }

    // MARK: - ToolchainRegistry

    @Test("ToolchainRegistry exposes MVP toolchains and post-MVP Rust WASI placeholder")
    func toolchainRegistryDescriptors() {
        let mvp = ToolchainRegistry.mvpToolchains()
        #expect(mvp.contains(where: { $0.id == "bun-1.5-jsc-ios" && $0.backend == .extensionWorker(.bun) }))
        #expect(mvp.contains(where: { $0.id == "vibearbor-shell" && $0.backend == .inProcessBuiltin }))
        #expect(mvp.contains(where: { $0.id == "vibearbor-git" && $0.backend == .extensionWorker(.git) }))
        #expect(mvp.contains(where: { $0.id == "omp" && $0.backend == .extensionWorker(.agent) }))
        #expect(mvp.contains(where: { $0.id == "wasi-host" && $0.backend == .wasiWebKitWorker }))

        let rust = ToolchainRegistry.rustWASIPlaceholder
        #expect(rust.id == "rust-wasi-v2")
        #expect(rust.version == "post-mvp")
        #expect(rust.backend == .wasiWebKitWorker)
        #expect(rust.exposedCommands.contains("cargo"))
        #expect(rust.exposedCommands.contains("rustc"))

        let all = ToolchainRegistry.allRegisteredToolchains()
        #expect(all.count == mvp.count + 1)
        #expect(ToolchainRegistry.descriptor(forCommand: "cargo") == rust)
        #expect(ToolchainRegistry.descriptor(forCommand: "bun") == ToolchainRegistry.bunRuntime)
    }

    // MARK: - WASIHostConstants

    @Test("WASIHostConstants smokeTestWasmBase64 decodes to valid WASI Preview 1 binary")
    func smokeTestWasmValidation() throws {
        let data = try #require(Data(base64Encoded: WASIHostConstants.smokeTestWasmBase64))
        let bytes = [UInt8](data)
        #expect(bytes.count > 32)
        // WebAssembly binary magic `\0asm` and version 1
        #expect(Array(bytes.prefix(8)) == [0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00])

        let ascii = String(decoding: bytes, as: UTF8.self)
        #expect(ascii.contains("wasi_snapshot_preview1"))
        #expect(ascii.contains("fd_write"))
        #expect(ascii.contains("proc_exit"))
        #expect(ascii.contains("_start"))
        #expect(ascii.contains("WASI_OK\n"))

        #expect(WASIHostConstants.runtimeHTML.contains("wasi_snapshot_preview1"))
        #expect(WASIHostConstants.runtimeHTML.contains("vibearborRunWASI"))
        #expect(WASIHostConstants.runtimeHTML.contains("vibearborPGliteStatus"))
    }

    // MARK: - VibeArborJSRuntime

    @Test("VibeArborJSRuntime executes --version and TypeScript eval")
    func jsRuntimeVersionAndTypeScriptEval() {
        let runtime = VibeArborJSRuntime()
        let tempDir = makeTempDirectory(prefix: "js-eval")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let versionRes = runtime.execute(argv: ["bun", "--version"], cwd: tempDir.path, env: [:])
        #expect(versionRes.exitCode == 0)
        #expect(versionRes.stdout.contains(VibeArborJSRuntime.runtimeVersion))

        let tsCode = """
        interface User { id: number; name: string; }
        type Label = string | number;
        function formatUser(user: User, prefix?: string): string {
            const tag: Label = prefix ?? "user";
            return (tag as string) + ":" + user.id + ":" + user.name;
        }
        const payload = { url: "https://example.com:8443/v1", ok: true };
        console.log(formatUser({ id: 7, name: "Ada" }, "dev"), payload.url);
        """
        let evalRes = runtime.execute(
            argv: ["bun", "eval", tsCode],
            cwd: tempDir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": tempDir.path]
        )
        #expect(evalRes.exitCode == 0, "stderr: \(evalRes.stderr)")
        #expect(evalRes.stdout.contains("dev:7:Ada https://example.com:8443/v1"))
    }

    @Test("VibeArborJSRuntime executes real SQLite3 queries via bun:sqlite")
    func jsRuntimeRealSQLiteQueries() {
        let runtime = VibeArborJSRuntime()
        let tempDir = makeTempDirectory(prefix: "js-sqlite")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let script = """
        import { Database } from "bun:sqlite";
        const db = new Database("app.sqlite");
        db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, qty INTEGER NOT NULL);");
        db.run("INSERT INTO items (name, qty) VALUES (?, ?)", ["apples", 3]);
        db.run("INSERT INTO items (name, qty) VALUES (?, ?)", ["oranges", 5]);
        const rows = db.query("SELECT id, name, qty FROM items WHERE qty >= ? ORDER BY id ASC").all(3);
        console.log(JSON.stringify(rows));
        db.close();
        """
        let res = runtime.execute(
            argv: ["bun", "eval", script],
            cwd: tempDir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": tempDir.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        #expect(res.stdout.contains("\"name\":\"apples\""))
        #expect(res.stdout.contains("\"qty\":5"))
        #expect(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("app.sqlite").path))
    }

    @Test("VibeArborJSRuntime bun test reports pass/fail counts and exit codes")
    func jsRuntimeBunTestRunner() throws {
        let runtime = VibeArborJSRuntime()
        let tempDir = makeTempDirectory(prefix: "js-test")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let passFile = tempDir.appendingPathComponent("math.test.ts")
        try """
        describe("math", () => {
            test("adds numbers", () => {
                const add = (a: number, b: number): number => a + b;
                expect(add(2, 3)).toBe(5);
                expect({ ok: true }).toEqual({ ok: true });
            });
        });
        """.write(to: passFile, atomically: true, encoding: .utf8)

        let passRes = runtime.execute(
            argv: ["bun", "test", "math.test.ts"],
            cwd: tempDir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": tempDir.path]
        )
        #expect(passRes.exitCode == 0, "stderr: \(passRes.stderr)")
        #expect(passRes.stdout.contains("1 pass"))
        #expect(passRes.stdout.contains("0 fail"))

        let failFile = tempDir.appendingPathComponent("broken.test.js")
        try """
        describe("broken", () => {
            it("passes once", () => { expect(1).toBe(1); });
            it("fails once", () => { expect(1).toBe(2); });
        });
        """.write(to: failFile, atomically: true, encoding: .utf8)

        let failRes = runtime.execute(
            argv: ["bun", "test"],
            cwd: tempDir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": tempDir.path]
        )
        #expect(failRes.exitCode == 1)
        #expect(failRes.stdout.contains("2 pass"))
        #expect(failRes.stdout.contains("1 fail"))
        #expect(failRes.stderr.contains("fails once"))
    }

    @Test("VibeArborJSRuntime bun install rewrites shims, writes lockfile, and blocks native addons")
    func jsRuntimeBunInstallAndNativeAddonBlock() throws {
        let runtime = VibeArborJSRuntime()
        let tempDir = makeTempDirectory(prefix: "js-install")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let prebundledDir = tempDir.appendingPathComponent("VibeArborInternal.noindex/bun/prebundled-shims", isDirectory: true)
        try FileManager.default.createDirectory(at: prebundledDir, withIntermediateDirectories: true)
        try Data("shim-tarball".utf8).write(to: prebundledDir.appendingPathComponent("esbuild-wasm.tgz"))

        let packageJSON = """
        {
          "name": "demo-app",
          "dependencies": {
            "esbuild": "^0.24.0",
            "better-sqlite3": "^11.0.0",
            "zod": "^3.23.8"
          }
        }
        """
        try packageJSON.write(
            to: tempDir.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )

        let installRes = runtime.execute(
            argv: ["bun", "install"],
            cwd: tempDir.path,
            env: [
                "VIBEARBOR_SANDBOX_ROOT": tempDir.path,
                "VIBEARBOR_OFFLINE_SHIM_ONLY": "1",
            ]
        )
        #expect(installRes.exitCode == 0, "stderr: \(installRes.stderr)")
        #expect(installRes.stdout.contains("esbuild -> esbuild-wasm"))
        #expect(installRes.stdout.contains("better-sqlite3 -> bun:sqlite"))

        let lockURL = tempDir.appendingPathComponent("bun.lock")
        #expect(FileManager.default.fileExists(atPath: lockURL.path))
        #expect(!FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("vibearbor.lock.json").path))
        let parsedLock = try BunLockfileCodec.parse(data: Data(contentsOf: lockURL))
        #expect(parsedLock.lockfileVersion == 1)
        #expect(parsedLock.workspaces[""]?.dependencies["esbuild"] == "^0.24.0")
        let clonedTarball = tempDir.appendingPathComponent("node_modules/.vibearbor-shims/esbuild-wasm/shim.tgz")
        #expect(FileManager.default.fileExists(atPath: clonedTarball.path))

        // Add a .node native addon dependency and verify Guideline 2.5.2 block
        let blockedPkgJSON = """
        {
          "name": "blocked-app",
          "dependencies": {
            "custom_binding.node": "1.0.0"
          }
        }
        """
        try blockedPkgJSON.write(
            to: tempDir.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        let blockedRes = runtime.execute(
            argv: ["bun", "install"],
            cwd: tempDir.path,
            env: [
                "VIBEARBOR_SANDBOX_ROOT": tempDir.path,
                "VIBEARBOR_OFFLINE_SHIM_ONLY": "1",
            ]
        )
        #expect(blockedRes.exitCode == 1)
        #expect(blockedRes.stderr.contains("Blocked native binary addon"))
        #expect(!blockedRes.stderr.contains("App Store"))
        #expect(!blockedRes.stderr.contains("2.5.2"))

        // Reject unsafe traversal package names such as ".."
        let traversalPkgJSON = """
        {
          "name": "traversal-app",
          "dependencies": {
            "..": "1.0.0"
          }
        }
        """
        try traversalPkgJSON.write(
            to: tempDir.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        let traversalRes = runtime.execute(
            argv: ["bun", "install"],
            cwd: tempDir.path,
            env: [
                "VIBEARBOR_SANDBOX_ROOT": tempDir.path,
                "VIBEARBOR_OFFLINE_SHIM_ONLY": "1",
            ]
        )
        #expect(traversalRes.exitCode == 1)
        #expect(traversalRes.stderr.contains("invalid or unsafe package name"))
    }

    @Test("VibeArborJSRuntime runs sqlite-smoke.ts and bun:test import script cleanly")
    func jsRuntimeM2SmokeScripts() throws {
        let runtime = VibeArborJSRuntime()
        let tempDir = makeTempDirectory(prefix: "js-m2-smoke")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sqliteSmoke = tempDir.appendingPathComponent("sqlite-smoke.ts")
        try """
        import { Database } from "bun:sqlite";
        const db = new Database(":memory:");
        db.exec("CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT)");
        const info = db.run("INSERT INTO t (name) VALUES (?)", ["vibe"]);
        const row = db.query("SELECT name FROM t").get() as { name: string };
        console.log(row.name, info.changes, info.lastInsertRowid);
        db.close();
        """.write(to: sqliteSmoke, atomically: true, encoding: .utf8)

        let sqliteRes = runtime.execute(
            argv: ["bun", "run", "sqlite-smoke.ts"],
            cwd: tempDir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": tempDir.path]
        )
        #expect(sqliteRes.exitCode == 0, "stderr: \(sqliteRes.stderr)")
        #expect(sqliteRes.stdout.contains("vibe 1 1"))

        let mathTest = tempDir.appendingPathComponent("math.test.ts")
        try """
        import { describe, expect, test } from "bun:test";
        describe("math", () => {
            test("adds", () => {
                const add = (a: number, b: number): number => a + b;
                expect(add(2, 3)).toBe(5);
            });
        });
        """.write(to: mathTest, atomically: true, encoding: .utf8)

        let testRes = runtime.execute(
            argv: ["bun", "test", "math.test.ts"],
            cwd: tempDir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": tempDir.path]
        )
        #expect(testRes.exitCode == 0, "stderr: \(testRes.stderr)")
        #expect(testRes.stdout.contains("1 pass"))
        #expect(testRes.stdout.contains("0 fail"))
    }

    @Test("VibeArborJSRuntime enforces sandbox boundaries and bun check syntax validation")
    func jsRuntimeSandboxAndCheck() throws {
        let runtime = VibeArborJSRuntime()
        let rootDir = makeTempDirectory(prefix: "js-sandbox")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let projectDir = rootDir.appendingPathComponent("workspace", isDirectory: true)
        let dbDir = rootDir.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        try "secret".write(to: dbDir.appendingPathComponent("forge-accounts.json"), atomically: true, encoding: .utf8)

        // Escape outside sandbox root
        let escapeRes = runtime.execute(
            argv: ["bun", "eval", #"Bun.file("/etc/passwd").text();"#],
            cwd: projectDir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": projectDir.path]
        )
        #expect(escapeRes.exitCode == 1)
        #expect(escapeRes.stderr.contains("escapes sandbox root"))

        // Protected internal DB path even if sandbox root is parent directory
        let dbRes = runtime.execute(
            argv: ["bun", "eval", #"Bun.file("VibeArborInternal.noindex/db/forge-accounts.json").text();"#],
            cwd: rootDir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": rootDir.path]
        )
        #expect(dbRes.exitCode == 1)
        #expect(dbRes.stderr.contains("protected database path"))

        // bun check valid & invalid syntax
        let validTS = projectDir.appendingPathComponent("ok.ts")
        try "const x: number = 123;\n".write(to: validTS, atomically: true, encoding: .utf8)
        let checkOk = runtime.execute(
            argv: ["bun", "check", "ok.ts"],
            cwd: projectDir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": projectDir.path]
        )
        #expect(checkOk.exitCode == 0)

        let badTS = projectDir.appendingPathComponent("bad.ts")
        try "const x = (;\n".write(to: badTS, atomically: true, encoding: .utf8)
        let checkBad = runtime.execute(
            argv: ["bun", "check", "bad.ts"],
            cwd: projectDir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": projectDir.path]
        )
        #expect(checkBad.exitCode == 1)
        #expect(checkBad.stderr.contains("bad.ts"))

        // Symlink escape checks for non-existent leaf targets (Bun.write + bun:sqlite Database)
        let outsideDir = rootDir.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let symDir = projectDir.appendingPathComponent("symdir")
        try FileManager.default.createSymbolicLink(at: symDir, withDestinationURL: outsideDir)

        let writeEscape = runtime.execute(
            argv: ["bun", "eval", #"Bun.write("symdir/new.txt", "x");"#],
            cwd: projectDir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": projectDir.path]
        )
        #expect(writeEscape.exitCode == 1)
        #expect(writeEscape.stderr.contains("escapes sandbox root"))
        #expect(FileManager.default.fileExists(atPath: outsideDir.appendingPathComponent("new.txt").path) == false)

        let dbEscape = runtime.execute(
            argv: ["bun", "eval", #"const { Database } = require("bun:sqlite"); new Database("symdir/new.sqlite");"#],
            cwd: projectDir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": projectDir.path]
        )
        #expect(dbEscape.exitCode == 1)
        #expect(dbEscape.stderr.contains("escapes sandbox root"))
        #expect(FileManager.default.fileExists(atPath: outsideDir.appendingPathComponent("new.sqlite").path) == false)

        // Broken symlink pointing outside sandbox must also be blocked
        let brokenSym = projectDir.appendingPathComponent("brokensym")
        try FileManager.default.createSymbolicLink(
            at: brokenSym,
            withDestinationURL: rootDir.appendingPathComponent("nonexistent-outside", isDirectory: true)
        )
        let brokenEscape = runtime.execute(
            argv: ["bun", "eval", #"Bun.write("brokensym/leaf.txt", "x");"#],
            cwd: projectDir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": projectDir.path]
        )
        #expect(brokenEscape.exitCode == 1)
        #expect(brokenEscape.stderr.contains("escapes sandbox root"))
    }

    private func makeTempDirectory(prefix: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
