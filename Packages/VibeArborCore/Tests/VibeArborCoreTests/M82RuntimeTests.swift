import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("M8.2 Multi-File JS/TS Runtime, Event Loop & Test Runner", .serialized, .jsRuntimeGate)
struct M82RuntimeTests {
    // MARK: - Multi-File ESM/CJS, Live Bindings, JSON, Circular Deps, tsconfig paths

    @Test("Multi-file ESM/CJS imports, live bindings, JSON modules, circular deps, tsconfig paths, and node_modules")
    func multiFileModuleLoadingAndResolution() throws {
        let root = makeTempDirectory(prefix: "m82-modules")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        {
          "compilerOptions": {
            "baseUrl": ".",
            "paths": {
              "@utils/*": ["src/utils/*"],
              "@cfg": ["src/config.json"]
            }
          }
        }
        """.write(to: root.appendingPathComponent("tsconfig.json"), atomically: true, encoding: .utf8)

        let utilsDir = root.appendingPathComponent("src/utils", isDirectory: true)
        try FileManager.default.createDirectory(at: utilsDir, withIntermediateDirectories: true)

        try #"{"appName":"VibeArbor","version":8}"#.write(
            to: root.appendingPathComponent("src/config.json"),
            atomically: true,
            encoding: .utf8
        )

        // Live-binding counter module
        try """
        export let count: number = 0;
        export function inc(): number {
            count += 1;
            return count;
        }
        export default function greet(who: string): string {
            return "hello:" + who;
        }
        """.write(to: utilsDir.appendingPathComponent("counter.ts"), atomically: true, encoding: .utf8)

        // Re-export + CJS interop
        try """
        module.exports = {
            multiply: function(a, b) { return a * b; }
        };
        """.write(to: utilsDir.appendingPathComponent("legacy.cjs"), atomically: true, encoding: .utf8)

        try """
        export * from "./counter";
        export { default as greetUser } from "./counter";
        """.write(to: utilsDir.appendingPathComponent("index.ts"), atomically: true, encoding: .utf8)

        // Circular dependency pair (a.ts <-> b.ts)
        try """
        import { fromB } from "./b";
        export function pingA(): string { return "A"; }
        export function runCircle(): string { return pingA() + ":" + fromB(); }
        """.write(to: root.appendingPathComponent("src/a.ts"), atomically: true, encoding: .utf8)

        try """
        import { pingA } from "./a";
        export function fromB(): string { return "B(" + pingA() + ")"; }
        """.write(to: root.appendingPathComponent("src/b.ts"), atomically: true, encoding: .utf8)

        // Dynamic import module
        try """
        export const dynValue = "dynamic-ok";
        """.write(to: root.appendingPathComponent("src/dyn.ts"), atomically: true, encoding: .utf8)

        // Scoped package in node_modules with `exports`
        let pkgDir = root.appendingPathComponent("node_modules/@acme/math", isDirectory: true)
        try FileManager.default.createDirectory(at: pkgDir.appendingPathComponent("dist"), withIntermediateDirectories: true)
        try """
        {
          "name": "@acme/math",
          "exports": {
            ".": {
              "import": "./dist/index.mjs",
              "default": "./dist/index.mjs"
            }
          }
        }
        """.write(to: pkgDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try "export function square(n) { return n * n; }\n".write(
            to: pkgDir.appendingPathComponent("dist/index.mjs"),
            atomically: true,
            encoding: .utf8
        )

        // Entrypoint
        let entry = root.appendingPathComponent("src/main.ts")
        try """
        import { count, inc, greetUser } from "@utils/index";
        import cfg from "@cfg";
        import legacy from "./utils/legacy.cjs";
        import { runCircle } from "./a";
        import { square } from "@acme/math";

        async function main() {
            const before = count;
            inc();
            inc();
            const after = count;
            const dyn = await import("./dyn");
            console.log(JSON.stringify({
                before,
                after,
                greet: greetUser("Ada"),
                app: cfg.appName,
                mul: legacy.multiply(6, 7),
                circle: runCircle(),
                sq: square(9),
                dyn: dyn.dynValue,
                hasMetaUrl: import.meta.url.startsWith("file://"),
                isMain: import.meta.main
            }));
        }
        main();
        """.write(to: entry, atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let res = runtime.execute(
            argv: ["bun", "run", "src/main.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""before":0"#))
        #expect(res.stdout.contains(#""after":2"#))
        #expect(res.stdout.contains(#""greet":"hello:Ada""#))
        #expect(res.stdout.contains(#""app":"VibeArbor""#))
        #expect(res.stdout.contains(#""mul":42"#))
        #expect(res.stdout.contains(#""circle":"A:B(A)""#))
        #expect(res.stdout.contains(#""sq":81"#))
        #expect(res.stdout.contains(#""dyn":"dynamic-ok""#))
        #expect(res.stdout.contains(#""hasMetaUrl":true"#))
        #expect(res.stdout.contains(#""isMain":true"#))
    }

    // MARK: - Cooperative JSEventLoop, Timers, Fetch, AbortController, process.exit, Bun.serve

    @Test("JSEventLoop runs timers, microtasks, unref(), structuredClone, TextEncoder/Decoder, and process.exit")
    func eventLoopTimersMicrotasksAndProcessExit() throws {
        let root = makeTempDirectory(prefix: "m82-loop")
        defer { try? FileManager.default.removeItem(at: root) }

        let runtime = VibeArborJSRuntime()
        let script = """
        const order: string[] = [];
        queueMicrotask(() => order.push("micro1"));
        const cancelled = setTimeout(() => order.push("should-not-run"), 5);
        clearTimeout(cancelled);

        const unrefTimer = setTimeout(() => order.push("unref-should-not-block"), 30000);
        unrefTimer.unref();

        setTimeout(() => {
            order.push("timer1");
            queueMicrotask(() => order.push("micro-after-timer"));
        }, 10);

        let ticks = 0;
        const iv = setInterval(() => {
            ticks++;
            order.push("iv" + ticks);
            if (ticks >= 2) clearInterval(iv);
        }, 8);

        const enc = new TextEncoder();
        const dec = new TextDecoder();
        const bytes = enc.encode("hi 🚀");
        const roundtrip = dec.decode(bytes.subarray(0, bytes.length));

        const cyclic: any = { name: "root" };
        cyclic.self = cyclic;
        const cloned = structuredClone(cyclic);

        const u = new URL("https://example.com/a/b?x=1&y=2");
        u.searchParams.append("z", "3");

        setTimeout(() => {
            console.log(JSON.stringify({
                order,
                roundtrip,
                clonedSelf: cloned.self === cloned && cloned.name === "root",
                b64: btoa("abc"),
                unb64: atob("YWJj"),
                uuidLen: crypto.randomUUID().length,
                perfGt0: performance.now() >= 0,
                params: u.searchParams.get("x") + ":" + u.searchParams.get("z")
            }));
        }, 40);
        """
        let res = runtime.execute(
            argv: ["bun", "eval", script],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""roundtrip":"hi 🚀""#))
        #expect(res.stdout.contains(#""clonedSelf":true"#))
        #expect(res.stdout.contains(#""b64":"YWJj""#))
        #expect(res.stdout.contains(#""unb64":"abc""#))
        #expect(res.stdout.contains(#""uuidLen":36"#))
        #expect(res.stdout.contains(#""params":"1:3""#))
        #expect(!res.stdout.contains("should-not-run"))
        #expect(!res.stdout.contains("unref-should-not-block"))

        // process.exit(42) sentinel returns exact code without stderr error
        let exitRes = runtime.execute(
            argv: ["bun", "eval", #"console.log("before-exit"); process.exit(42); console.log("after-exit");"#],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(exitRes.exitCode == 42)
        #expect(exitRes.stdout.contains("before-exit"))
        #expect(!exitRes.stdout.contains("after-exit"))
        #expect(exitRes.stderr.isEmpty)
    }

    @Test("JSEventLoop fetch supports mock URLProtocol, AbortController, and blocks file:// URLs")
    func fetchAndAbortController() async throws {
        let root = makeTempDirectory(prefix: "m82-fetch")
        defer { try? FileManager.default.removeItem(at: root) }

        MockM82URLProtocol.configure { request in
            let url = request.url!
            if url.path == "/delay" {
                Thread.sleep(forTimeInterval: 0.35)
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data("late".utf8), resp)
            }
            if url.path == "/echo" {
                let auth = request.value(forHTTPHeaderField: "X-Custom") ?? ""
                let payload = #"{"ok":true,"method":"\#(request.httpMethod ?? "GET")","hdr":"\#(auth)"}"#
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (Data(payload.utf8), resp)
            }
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (Data(), resp)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockM82URLProtocol.self]
        let session = URLSession(configuration: config)
        let runtime = VibeArborJSRuntime(urlSession: session)

        let script = """
        async function run() {
            const resp = await fetch("https://api.example.com/echo", {
                method: "POST",
                headers: { "X-Custom": "vibe-token" },
                body: "hello"
            });
            const json = await resp.json();

            let fileBlocked = false;
            try {
                await fetch("file:///etc/passwd");
            } catch (err) {
                fileBlocked = String(err).includes("file://");
            }

            const ac = new AbortController();
            setTimeout(() => ac.abort("user-cancelled"), 20);
            let aborted = false;
            try {
                await fetch("https://api.example.com/delay", { signal: ac.signal });
            } catch (err) {
                aborted = err.name === "AbortError";
            }

            console.log(JSON.stringify({
                ok: resp.ok,
                status: resp.status,
                json,
                fileBlocked,
                aborted
            }));
        }
        run();
        """
        let res = await runtime.executeAsync(
            argv: ["bun", "eval", script],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""ok":true"#))
        #expect(res.stdout.contains(#""method":"POST""#))
        #expect(res.stdout.contains(#""hdr":"vibe-token""#))
        #expect(res.stdout.contains(#""fileBlocked":true"#))
        #expect(res.stdout.contains(#""aborted":true"#))
    }

    @Test("VibeArborJSRuntime executeAsync cancels sleeping JS loop cleanly and Bun.serve validates fetch")
    func asyncCancellationAndBunServeHook() async throws {
        let root = makeTempDirectory(prefix: "m82-cancel")
        defer { try? FileManager.default.removeItem(at: root) }

        let runtime = VibeArborJSRuntime(onServeRequest: { reg in
            if reg.port == 9999 {
                return "Port 9999 blocked by test hook"
            }
            return nil
        })

        let task = Task {
            await runtime.executeAsync(
                argv: ["bun", "eval", "setTimeout(() => console.log('never'), 10000);"],
                cwd: root.path,
                env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
            )
        }
        try await Task.sleep(for: .milliseconds(60))
        task.cancel()
        let cancelRes = await task.value
        #expect(cancelRes.exitCode == 130)

        let serveBad = runtime.execute(
            argv: ["bun", "eval", "Bun.serve({ port: 3000 });"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(serveBad.exitCode == 1)
        #expect(serveBad.stderr.contains("fetch"))

        let serveGood = runtime.execute(
            argv: ["bun", "eval", "const s = Bun.serve({ port: 4123, fetch(req) { return new Response('ok'); } }); console.log(s.port, s.url.origin); s.stop();"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(serveGood.exitCode == 0, "stderr: \(serveGood.stderr)")
        #expect(serveGood.stdout.contains("4123 http://127.0.0.1:4123"))
    }

    // MARK: - Node Built-ins & Sandbox Enforcement

    @Test("node:fs, node:fs/promises, and SandboxPolicy enforcement")
    func nodeFSAndSandbox() throws {
        let root = makeTempDirectory(prefix: "m82-fs")
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let dbDir = root.appendingPathComponent("VibeArborInternal.noindex/db", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        try "secret-db".write(to: dbDir.appendingPathComponent("app.db"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let script = """
        import fs from "node:fs";
        import fsp from "node:fs/promises";
        import path from "node:path";

        async function run() {
            fs.mkdirSync("sub/nested", { recursive: true });
            fs.writeFileSync("sub/nested/a.txt", "hello");
            fs.appendFileSync("sub/nested/a.txt", " world");
            const txt = fs.readFileSync("sub/nested/a.txt", "utf8");
            const buf = fs.readFileSync("sub/nested/a.txt");
            fs.copyFileSync("sub/nested/a.txt", "sub/b.txt");
            fs.renameSync("sub/b.txt", "sub/c.txt");
            const entries = fs.readdirSync("sub", { withFileTypes: true }).map(d => d.name + ":" + d.isFile() + ":" + d.isDirectory());
            const st = fs.statSync("sub/c.txt");
            const real = fs.realpathSync("sub/c.txt");

            await fsp.writeFile("sub/async.txt", "async-ok");
            const asyncTxt = await fsp.readFile("sub/async.txt", "utf8");
            fs.unlinkSync("sub/async.txt");

            let escapeErr = "";
            try { fs.readFileSync("../../etc/passwd", "utf8"); } catch (e) { escapeErr = String(e); }

            console.log(JSON.stringify({
                txt,
                isBuf: Buffer.isBuffer(buf),
                entries,
                size: st.size,
                isFile: st.isFile(),
                realEndsWith: real.endsWith("sub/c.txt"),
                asyncTxt,
                escapeBlocked: escapeErr.includes("escapes sandbox root"),
                outsideExists: fs.existsSync("../../etc/passwd")
            }));
            fs.rmSync("sub", { recursive: true, force: true });
        }
        run();
        """
        let res = runtime.execute(
            argv: ["bun", "eval", script],
            cwd: workspace.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": workspace.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""txt":"hello world""#))
        #expect(res.stdout.contains(#""isBuf":true"#))
        #expect(res.stdout.contains(#""c.txt:true:false""#))
        #expect(res.stdout.contains(#""nested:false:true""#))
        #expect(res.stdout.contains(#""size":11"#))
        #expect(res.stdout.contains(#""asyncTxt":"async-ok""#))
        #expect(res.stdout.contains(#""escapeBlocked":true"#))
        #expect(res.stdout.contains(#""outsideExists":false"#))

        // Protected internal DB path rejection even if sandboxRoot is parent dir
        let dbBlocked = runtime.execute(
            argv: ["bun", "eval", #"const fs = require("node:fs"); fs.readFileSync("VibeArborInternal.noindex/db/app.db", "utf8");"#],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(dbBlocked.exitCode == 1)
        #expect(dbBlocked.stderr.contains("protected database path"))
    }

    @Test("node:path, node:buffer, node:crypto, node:events, node:assert, node:url, node:os, Bun.Glob")
    func nodeCoreModulesAndBunGlob() throws {
        let root = makeTempDirectory(prefix: "m82-builtins")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: root.appendingPathComponent("src/nested"), withIntermediateDirectories: true)
        try "a".write(to: root.appendingPathComponent("src/one.ts"), atomically: true, encoding: .utf8)
        try "b".write(to: root.appendingPathComponent("src/nested/two.tsx"), atomically: true, encoding: .utf8)
        try "c".write(to: root.appendingPathComponent("src/ignore.txt"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let script = """
        import path from "node:path";
        import { Buffer } from "node:buffer";
        import crypto from "node:crypto";
        import EventEmitter from "node:events";
        import assert from "node:assert/strict";
        import { fileURLToPath, pathToFileURL } from "node:url";
        import os from "node:os";

        async function run() {
            assert.strictEqual(path.join("a", "b", "../c.ts"), "a/c.ts");
            assert.strictEqual(path.extname("file.test.ts"), ".ts");
            assert.strictEqual(path.basename("/tmp/foo.ts", ".ts"), "foo");
            assert.strictEqual(path.relative("/a/b", "/a/c/d"), "../c/d");

            const b1 = Buffer.from("hello", "utf8");
            const b2 = Buffer.from(b1.toString("base64"), "base64");
            assert.strictEqual(b2.toString("hex"), "68656c6c6f");
            const b3 = Buffer.concat([b1, Buffer.from("!")]);
            assert.strictEqual(b3.subarray(0, 5).toString(), "hello");

            const sha = crypto.createHash("sha256").update("abc").digest("hex");
            assert.strictEqual(sha, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
            const hmac = crypto.createHmac("sha256", "key").update("msg").digest("hex");
            assert.strictEqual(hmac.length, 64);
            assert.strictEqual(crypto.randomBytes(16).length, 16);

            const ee = new EventEmitter();
            let hits = 0;
            ee.on("ping", (n) => { hits += n; });
            ee.once("ping", (n) => { hits += n * 10; });
            ee.emit("ping", 2);
            ee.emit("ping", 2);
            assert.strictEqual(hits, 24);

            const fileUrl = pathToFileURL("/a/b/c.ts").href;
            assert.strictEqual(fileURLToPath(fileUrl), "/a/b/c.ts");
            assert.ok(os.tmpdir().includes(".vibearbor-tmp"));

            const glob = new Bun.Glob("src/**/*.{ts,tsx}");
            assert.ok(glob.match("src/nested/two.tsx"));
            assert.ok(!glob.match("src/ignore.txt"));
            const syncFiles = Array.from(glob.scanSync());
            const asyncFiles: string[] = [];
            for await (const f of glob.scan()) asyncFiles.push(f);

            console.log(JSON.stringify({ syncFiles, asyncFiles }));
        }
        run();
        """
        let res = runtime.execute(
            argv: ["bun", "eval", script],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""syncFiles":["src/nested/two.tsx","src/one.ts"]"#))
        #expect(res.stdout.contains(#""asyncFiles":["src/nested/two.tsx","src/one.ts"]"#))
    }

    // MARK: - bun:sqlite Transactions & Named Parameters

    @Test("bun:sqlite transaction() rollback on throw, savepoints, named parameters, and values()")
    func sqliteTransactionsAndNamedParams() throws {
        let root = makeTempDirectory(prefix: "m82-sqlite")
        defer { try? FileManager.default.removeItem(at: root) }

        let runtime = VibeArborJSRuntime()
        let script = """
        import { Database } from "bun:sqlite";

        const db = new Database("tx.sqlite");
        db.exec("CREATE TABLE accounts (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, balance INTEGER NOT NULL);");

        const insert = db.prepare("INSERT INTO accounts (name, balance) VALUES ($name, :balance)");
        const insertMany = db.transaction((items) => {
            for (const item of items) {
                if (item.balance < 0) throw new Error("negative balance");
                insert.run({ name: item.name, balance: item.balance });
            }
        });

        insertMany([{ name: "Alice", balance: 100 }, { name: "Bob", balance: 200 }]);

        let rolledBack = false;
        try {
            insertMany.immediate([{ name: "Charlie", balance: 50 }, { name: "Evil", balance: -1 }]);
        } catch (err) {
            rolledBack = String(err).includes("negative balance");
        }

        const alice = db.query("SELECT name, balance FROM accounts WHERE name = @name").get({ "@name": "Alice" });
        const vals = db.query("SELECT name, balance FROM accounts ORDER BY id ASC").values();
        db.close();

        console.log(JSON.stringify({ rolledBack, alice, vals }));
        """
        let res = runtime.execute(
            argv: ["bun", "eval", script],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        let trimmed = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = try #require(trimmed.data(using: .utf8))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["rolledBack"] as? Bool == true)
        let alice = try #require(json["alice"] as? [String: Any])
        #expect(alice["name"] as? String == "Alice")
        #expect((alice["balance"] as? NSNumber)?.intValue == 100)
        let vals = try #require(json["vals"] as? [[Any]])
        #expect(vals.count == 2)
        #expect(vals[0][0] as? String == "Alice")
        #expect((vals[0][1] as? NSNumber)?.intValue == 100)
        #expect(vals[1][0] as? String == "Bob")
        #expect((vals[1][1] as? NSNumber)?.intValue == 200)
        #expect(!res.stdout.contains("Charlie"))
    }

    // MARK: - Async bun:test & vitest Runner

    @Test("bun:test & vitest runner supports async tests, hooks, mocks, matchers, skip/only, bail, and -t filter")
    func testRunnerVitestAndBunTestFeatures() throws {
        let root = makeTempDirectory(prefix: "m82-test")
        defer { try? FileManager.default.removeItem(at: root) }

        let vitestFile = root.appendingPathComponent("suite.test.ts")
        try """
        import { describe, it, expect, beforeAll, afterAll, beforeEach, afterEach, vi } from "vitest";

        const events: string[] = [];
        const svc = { compute: (x: number) => x * 2 };

        describe("vitest compat", () => {
            beforeAll(async () => {
                await Bun.sleep(5);
                events.push("beforeAll");
            });
            afterAll(() => {
                events.push("afterAll");
            });
            beforeEach(() => { events.push("beforeEach"); });
            afterEach(() => { events.push("afterEach"); });

            it("supports async and matchers", async () => {
                await Bun.sleep(5);
                expect(0.1 + 0.2).toBeCloseTo(0.3, 5);
                expect({ a: 1, b: { c: "hello" }, extra: true }).toMatchObject({
                    a: expect.any(Number),
                    b: { c: expect.stringContaining("ell") }
                });
                expect([1, 2, 3]).toEqual(expect.arrayContaining([3, 1]));
                expect({ user: { name: "Ada" } }).toHaveProperty("user.name", "Ada");
                expect(() => { throw new Error("boom"); }).toThrow(/boom/);
                await expect(Promise.resolve(42)).resolves.toBe(42);
                await expect(Promise.reject(new Error("nope"))).rejects.toThrow("nope");
            });

            it("supports spies and mock functions", () => {
                const fn = vi.fn((a: number) => a + 1);
                expect(fn(4)).toBe(5);
                expect(fn).toHaveBeenCalledTimes(1);
                expect(fn).toHaveBeenCalledWith(4);
                expect(fn).toHaveBeenLastCalledWith(4);

                const spy = vi.spyOn(svc, "compute");
                expect(svc.compute(3)).toBe(6);
                expect(spy).toHaveBeenCalledWith(3);
                spy.mockRestore();
            });

            it.each([[1, 2, 3], [4, 5, 9]])("each %i + %i = %i", (a, b, sum) => {
                expect(a + b).toBe(sum);
            });

            it.skip("skipped case", () => {
                expect(1).toBe(2);
            });
        });
        """.write(to: vitestFile, atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let passRes = runtime.execute(
            argv: ["vitest", "run", "suite.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(passRes.exitCode == 0, "stderr: \(passRes.stderr)\nstdout: \(passRes.stdout)")
        #expect(passRes.stdout.contains("4 pass"))
        #expect(passRes.stdout.contains("0 fail"))
        #expect(passRes.stdout.contains("1 skip"))

        // Verify -t filter
        let filterRes = runtime.execute(
            argv: ["bun", "test", "-t", "spies", "suite.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(filterRes.exitCode == 0)
        #expect(filterRes.stdout.contains("1 pass"))

        // Verify --bail stops on first failure
        let bailFile = root.appendingPathComponent("bail.test.ts")
        try """
        import { test, expect } from "bun:test";
        test("first fails", () => { expect(1).toBe(2); });
        test("second would pass", () => { expect(1).toBe(1); });
        """.write(to: bailFile, atomically: true, encoding: .utf8)

        let bailRes = runtime.execute(
            argv: ["bun", "test", "--bail", "bail.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(bailRes.exitCode == 1)
        #expect(bailRes.stdout.contains("0 pass"))
        #expect(bailRes.stdout.contains("1 fail"))

        // Verify .only runs only focused test
        let onlyFile = root.appendingPathComponent("only.test.ts")
        try """
        import { test, expect } from "bun:test";
        test("ignored", () => { expect(1).toBe(2); });
        test.only("focused", () => { expect(2).toBe(2); });
        """.write(to: onlyFile, atomically: true, encoding: .utf8)

        let onlyRes = runtime.execute(
            argv: ["bun", "test", "only.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(onlyRes.exitCode == 0)
        #expect(onlyRes.stdout.contains("1 pass"))
        #expect(onlyRes.stdout.contains("1 skip"))

        // Verify toMatchSnapshot creates and matches .snap v1 cleanly (graduated in M19)
        let snapFile = root.appendingPathComponent("snap.test.ts")
        try """
        import { test, expect } from "bun:test";
        test("snap", () => { expect({ a: 1 }).toMatchSnapshot(); });
        """.write(to: snapFile, atomically: true, encoding: .utf8)

        let snapRes = runtime.execute(
            argv: ["bun", "test", "snap.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(snapRes.exitCode == 0, "stderr: \(snapRes.stderr)")
        #expect(snapRes.stdout.contains("1 pass"))
    }

    @Test("CLI flags (--bun, --preload, node, tsc, vite), node:module createRequire, node:util, and vi.mock")
    func cliFlagsUtilModuleAndViMock() throws {
        let root = makeTempDirectory(prefix: "m82-extra")
        defer { try? FileManager.default.removeItem(at: root) }

        try "globalThis.__PRELOADED__ = 'yes';\n".write(
            to: root.appendingPathComponent("preload.ts"),
            atomically: true,
            encoding: .utf8
        )
        try """
        import util from "node:util";
        import { createRequire } from "node:module";
        const req = createRequire(import.meta.path);
        const pathMod = req("node:path");
        const asyncFn = util.promisify((x: number, cb: (err: any, val: number) => void) => cb(null, x * 10));
        asyncFn(3).then((val: number) => {
            console.log(util.format("%s:%d:%s", (globalThis as any).__PRELOADED__, val, pathMod.basename("/a/b.ts")));
        });
        """.write(to: root.appendingPathComponent("app.ts"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let preloadRes = runtime.execute(
            argv: ["bun", "--bun", "--preload", "preload.ts", "run", "app.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(preloadRes.exitCode == 0, "stderr: \(preloadRes.stderr)")
        #expect(preloadRes.stdout.contains("yes:30:b.ts"))

        let nodeRes = runtime.execute(
            argv: ["node", "preload.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(nodeRes.exitCode == 0)

        let tscRes = runtime.execute(
            argv: ["tsc", "--noEmit"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(tscRes.exitCode == 0, "stderr: \(tscRes.stderr)")
        #expect(tscRes.stdout.contains("2 file(s) ok"))

        let viteRes = runtime.execute(
            argv: ["vite", "--version"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(viteRes.exitCode == 0)
        #expect(viteRes.stdout.contains("vite/"))

        // vi.mock + @testing-library/react actionable warning
        try "export const val = 'real';\n".write(
            to: root.appendingPathComponent("dep.ts"),
            atomically: true,
            encoding: .utf8
        )
        try """
        import { test, expect, vi } from "bun:test";
        vi.mock("./dep", () => ({ val: "mocked" }));
        test("mocked module", async () => {
            const dep = await import("./dep");
            expect(dep.val).toBe("mocked");
            try { require("@testing-library/react"); } catch (_) {}
        });
        """.write(to: root.appendingPathComponent("mock.test.ts"), atomically: true, encoding: .utf8)

        let mockTestRes = runtime.execute(
            argv: ["bun", "test", "mock.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(mockTestRes.exitCode == 0, "stderr: \(mockTestRes.stderr)\nstdout: \(mockTestRes.stdout)")
        #expect(mockTestRes.stdout.contains("1 pass"))
        #expect(mockTestRes.stderr.contains("post-M8"))
    }

    // MARK: - ShellSessionManager External Command Routing

    @Test("CompositeExternalCommandRouter routes bun, bunx, node, npx, vite, vitest, tsc to bunHandler")
    func shellSessionManagerRouting() async throws {
        let recorded = LockedArgvRecorder()
        let router = CompositeExternalCommandRouter(
            bunHandler: { argv, _, _ in
                recorded.append(argv)
                return (0, argv.joined(separator: " "), "")
            }
        )

        let commands: [[String]] = [
            ["bun", "run", "index.ts"],
            ["bunx", "tsc", "--noEmit"],
            ["node", "server.js"],
            ["npx", "vitest", "run"],
            ["vite", "--version"],
            ["vitest", "run"],
            ["tsc", "--noEmit"],
        ]

        for cmd in commands {
            let res = await router.executeExternalCommand(argv: cmd, cwd: "/tmp", stdin: nil)
            #expect(res.exitCode == 0, "Failed for \(cmd)")
        }

        let captured = recorded.snapshot()
        #expect(captured == [
            ["run", "index.ts"],
            ["tsc", "--noEmit"],
            ["node", "server.js"],
            ["npx", "vitest", "run"],
            ["vite", "--version"],
            ["vitest", "run"],
            ["tsc", "--noEmit"],
        ])
    }

    // MARK: - M8.2 Code Review Regression Tests

    @Test("CRITICAL #1: SQLite authorizer denies ATTACH DATABASE, DETACH, and load_extension")
    func sqliteAuthorizerBlocksAttachAndLoadExtension() throws {
        let root = makeTempDirectory(prefix: "m82-sqlite-auth")
        defer { try? FileManager.default.removeItem(at: root) }

        let outsideDB = makeTempDirectory(prefix: "m82-outside-db")
        defer { try? FileManager.default.removeItem(at: outsideDB) }
        let stolenPath = outsideDB.appendingPathComponent("secret.sqlite").path

        let runtime = VibeArborJSRuntime()
        let script = """
        import { Database } from "bun:sqlite";

        const db = new Database("main.sqlite");
        let attachDenied = false;
        try {
            db.exec("ATTACH DATABASE " + JSON.stringify(\(String(reflecting: stolenPath))) + " AS stolen");
        } catch (err) {
            attachDenied = /not authorized|denied|attach/i.test(String(err));
        }

        let loadExtDenied = false;
        try {
            db.query("SELECT LOAD_EXTENSION('/tmp/evil.dylib')").all();
        } catch (err) {
            loadExtDenied = /not authorized|denied|load_extension/i.test(String(err));
        }
        db.close();
        console.log(JSON.stringify({ attachDenied, loadExtDenied }));
        """
        let res = runtime.execute(
            argv: ["bun", "eval", script],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""attachDenied":true"#))
        #expect(res.stdout.contains(#""loadExtDenied":true"#))
    }

    @Test("CRITICAL #2: JSEventLoop performSync after stop() returns nil without deadlocking")
    func eventLoopPerformSyncAfterStopDoesNotDeadlock() throws {
        let eventLoop = JSEventLoop(urlSession: URLSession.shared)
        let beforeStop = eventLoop.performSync { 42 }
        #expect(beforeStop == 42)
        eventLoop.stop()
        let afterStop = eventLoop.performSync { 99 }
        #expect(afterStop == nil)
    }

    @Test("MAJOR #5: SandboxPolicy blocks mixed-case VibeArborInternal.noindex/DB paths")
    func sandboxBlocksMixedCaseProtectedDatabasePath() throws {
        let root = makeTempDirectory(prefix: "m82-case-db")
        defer { try? FileManager.default.removeItem(at: root) }

        let dbDir = root.appendingPathComponent("VibeArborInternal.noindex/DB", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        try "top-secret".write(to: dbDir.appendingPathComponent("secret.db"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let res = runtime.execute(
            argv: ["bun", "eval", #"const fs = require("node:fs"); fs.readFileSync("VibeArborInternal.noindex/DB/secret.db", "utf8");"#],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 1)
        #expect(res.stderr.contains("protected database path"))
    }

    @Test("MAJOR #6: Caught require('./bad') does not poison session.lastError")
    func caughtModuleThrowDoesNotPoisonLastError() throws {
        let root = makeTempDirectory(prefix: "m82-mod-throw")
        defer { try? FileManager.default.removeItem(at: root) }

        try "throw new Error('boom-from-bad-module');\n".write(
            to: root.appendingPathComponent("bad.ts"),
            atomically: true,
            encoding: .utf8
        )
        try """
        let caughtMsg = "";
        try {
            require("./bad");
        } catch (err) {
            caughtMsg = String(err);
        }
        console.log(JSON.stringify({ caught: caughtMsg.includes("boom-from-bad-module") }));
        """.write(
            to: root.appendingPathComponent("good.ts"),
            atomically: true,
            encoding: .utf8
        )

        let runtime = VibeArborJSRuntime()
        let caughtRes = runtime.execute(
            argv: ["bun", "run", "good.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(caughtRes.exitCode == 0, "stderr: \(caughtRes.stderr)")
        #expect(caughtRes.stderr.isEmpty)
        #expect(caughtRes.stdout.contains(#""caught":true"#))

        // Uncaught top-level failure still fails with exitCode 1
        let uncaughtRes = runtime.execute(
            argv: ["bun", "run", "bad.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(uncaughtRes.exitCode == 1)
        #expect(uncaughtRes.stderr.contains("boom-from-bad-module"))
    }

    @Test("MAJOR #7: TestRunner resolves vi.mock relative to test file, handles nested/skipped suites, and fails on uncaught timer exceptions")
    func testRunnerRegressionFixes() throws {
        let root = makeTempDirectory(prefix: "m82-runner-fixes")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. vi.mock relative to subdirectory test file
        let subDir = root.appendingPathComponent("tests/sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try "export const value = 'real';\n".write(
            to: subDir.appendingPathComponent("dep.ts"),
            atomically: true,
            encoding: .utf8
        )
        try """
        import { test, expect, vi } from "bun:test";
        vi.mock("./dep", () => ({ value: "mocked-sub" }));
        test("subdirectory mock", async () => {
            const dep = await import("./dep");
            expect(dep.value).toBe("mocked-sub");
        });
        """.write(
            to: subDir.appendingPathComponent("sub.test.ts"),
            atomically: true,
            encoding: .utf8
        )

        let runtime = VibeArborJSRuntime()
        let mockRes = runtime.execute(
            argv: ["bun", "test", "tests/sub/sub.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(mockRes.exitCode == 0, "stderr: \(mockRes.stderr)\nstdout: \(mockRes.stdout)")
        #expect(mockRes.stdout.contains("1 pass"))

        // 2. Nested-only describe runs beforeAll/afterAll; all-skipped describe skips beforeAll/afterAll
        try """
        import { describe, test, expect, beforeAll, afterAll } from "bun:test";
        const log: string[] = [];

        describe("outer-only-nested", () => {
            beforeAll(() => { log.push("outer-beforeAll"); });
            afterAll(() => {
                log.push("outer-afterAll");
                console.log("HOOKS:" + log.join(","));
            });
            describe("inner", () => {
                test("runs", () => {
                    expect(log).toEqual(["outer-beforeAll"]);
                });
            });
        });

        describe("all-skipped", () => {
            beforeAll(() => { throw new Error("should-not-run-beforeAll"); });
            afterAll(() => { throw new Error("should-not-run-afterAll"); });
            test.skip("skipped", () => {});
        });
        """.write(
            to: root.appendingPathComponent("nested-hooks.test.ts"),
            atomically: true,
            encoding: .utf8
        )

        let hooksRes = runtime.execute(
            argv: ["bun", "test", "nested-hooks.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(hooksRes.exitCode == 0, "stderr: \(hooksRes.stderr)\nstdout: \(hooksRes.stdout)")
        #expect(hooksRes.stdout.contains("1 pass"))
        #expect(hooksRes.stdout.contains("1 skip"))
        #expect(hooksRes.stdout.contains("HOOKS:outer-beforeAll,outer-afterAll"))

        // 3. Uncaught exception inside setTimeout during a test fails that test
        try """
        import { test, expect } from "bun:test";
        test("timer throw", async () => {
            setTimeout(() => { throw new Error("uncaught-timer-boom"); }, 5);
            await Bun.sleep(20);
            expect(1).toBe(1);
        });
        test("following test still passes", () => {
            expect(2).toBe(2);
        });
        """.write(
            to: root.appendingPathComponent("timer-throw.test.ts"),
            atomically: true,
            encoding: .utf8
        )

        let timerErrRes = runtime.execute(
            argv: ["bun", "test", "timer-throw.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(timerErrRes.exitCode == 1, "stdout: \(timerErrRes.stdout)")
        #expect(timerErrRes.stdout.contains("1 pass"))
        #expect(timerErrRes.stdout.contains("1 fail"))
        #expect(timerErrRes.stderr.contains("uncaught-timer-boom"))
    }

    @Test("MINOR #1-#6: URL searchParams sync, tsc -p, TS ESM .js->.ts, describe.each/Date match/deepEquals, SSRF IP blocking")
    func minorFixesVerification() throws {
        let root = makeTempDirectory(prefix: "m82-minor")
        defer { try? FileManager.default.removeItem(at: root) }

        // Minor #4: .js -> .ts ESM import resolution
        try "export const esmVal = 'from-ts';\n".write(
            to: root.appendingPathComponent("helper.ts"),
            atomically: true,
            encoding: .utf8
        )
        try """
        import { esmVal } from "./helper.js";
        import assert from "node:assert/strict";

        // Minor #1: URL searchParams._onChange updates search & href
        const u = new URL("https://example.com/path?a=1#frag");
        u.searchParams.set("k", "v");
        assert.strictEqual(u.search, "?a=1&k=v");
        assert.strictEqual(u.href, "https://example.com/path?a=1&k=v#frag");

        // Minor #5: Bun.deepEquals strict=false vs strict=true
        assert.strictEqual(Bun.deepEquals({ a: 1, b: undefined }, { a: 1 }, false), true);
        assert.strictEqual(Bun.deepEquals({ a: 1, b: undefined }, { a: 1 }, true), false);

        console.log(JSON.stringify({ esmVal, search: u.search, href: u.href }));
        """.write(
            to: root.appendingPathComponent("entry.ts"),
            atomically: true,
            encoding: .utf8
        )
        try #"{ "compilerOptions": { "strict": true } }"#.write(
            to: root.appendingPathComponent("tsconfig.json"),
            atomically: true,
            encoding: .utf8
        )

        let runtime = VibeArborJSRuntime()
        let runRes = runtime.execute(
            argv: ["bun", "run", "entry.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(runRes.exitCode == 0, "stderr: \(runRes.stderr)")
        #expect(runRes.stdout.contains(#""esmVal":"from-ts""#))

        // Minor #2: tsc -p tsconfig.json --noEmit does not syntax-check tsconfig.json
        let tscRes = runtime.execute(
            argv: ["tsc", "-p", "tsconfig.json", "--noEmit"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(tscRes.exitCode == 0, "stderr: \(tscRes.stderr)")
        #expect(tscRes.stdout.contains("2 file(s) ok"))

        // Minor #5: describe.each tagged template + Date/RegExp in toMatchObject
        try """
        import { describe, test, expect } from "bun:test";
        describe.each`
            a    | b    | sum
            ${1} | ${2} | ${3}
            ${4} | ${5} | ${9}
        `("table $a + $b", ({ a, b, sum }) => {
            test("adds", () => {
                expect(a + b).toBe(sum);
            });
        });

        test("toMatchObject checks Date and RegExp values", () => {
            expect({ d: new Date(1000), r: /abc/i }).toMatchObject({ d: new Date(1000), r: /abc/i });
            expect({ d: new Date(1000) }).not.toMatchObject({ d: new Date(2000) });
            expect({ r: /abc/i }).not.toMatchObject({ r: /xyz/ });
        });
        """.write(
            to: root.appendingPathComponent("minor5.test.ts"),
            atomically: true,
            encoding: .utf8
        )
        let testRes = runtime.execute(
            argv: ["bun", "test", "minor5.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(testRes.exitCode == 0, "stderr: \(testRes.stderr)\nstdout: \(testRes.stdout)")
        #expect(testRes.stdout.contains("3 pass"))

        // Minor #6: validateFetchURL blocks private/link-local/metadata IPs even over https, while allowing loopback
        let blockedURLs = [
            "https://169.254.169.254/latest/meta-data/",
            "https://10.0.0.1/admin",
            "https://192.168.1.1/",
            "https://172.16.0.1/",
            "https://[fe80::1]/",
            "https://[fc00::1]/",
            "https://[::ffff:169.254.169.254]/",
        ]
        for raw in blockedURLs {
            let url = try #require(URL(string: raw))
            #expect(JSEventLoop.validateFetchURL(url) != nil, "Expected \(raw) to be blocked")
        }

        let allowedURLs = [
            "http://127.0.0.1:3000/api",
            "http://localhost:5173/",
            "http://[::1]:8080/",
            "https://api.example.com/v1",
        ]
        for raw in allowedURLs {
            let url = try #require(URL(string: raw))
            #expect(JSEventLoop.validateFetchURL(url) == nil, "Expected \(raw) to be allowed")
        }
    }

    @Test("OXC-like JSModuleCompiling output rewrites dynamic import() while preserving __vaImportMeta and regex literals")
    func oxcCompiledOutputRewritesDynamicImportAndSkipsRegexLiterals() throws {
        let root = makeTempDirectory(prefix: "m82-oxc-dyn")
        defer { try? FileManager.default.removeItem(at: root) }

        try #"exports.dynValue = "from-oxc-dyn";"#.write(
            to: root.appendingPathComponent("dyn.js"),
            atomically: true,
            encoding: .utf8
        )
        try """
        const reImport = /import\\(/;
        const reQuote = /'/;
        const metaUrl = __vaImportMeta.url;
        import("./dyn").then((m) => {
            console.log(JSON.stringify({
                dyn: m.dynValue,
                reImportSrc: reImport.source,
                reQuoteSrc: reQuote.source,
                hasFileUrl: metaUrl.startsWith("file://")
            }));
        });
        """.write(
            to: root.appendingPathComponent("entry.js"),
            atomically: true,
            encoding: .utf8
        )

        let runtime = VibeArborJSRuntime(moduleCompiler: MockOXCLikeModuleCompiler())
        let res = runtime.execute(
            argv: ["bun", "run", "entry.js"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""dyn":"from-oxc-dyn""#))
        #expect(res.stdout.contains(#""reImportSrc":"import\\(""#))
        #expect(res.stdout.contains(#""reQuoteSrc":"'""#))
        #expect(res.stdout.contains(#""hasFileUrl":true"#))
    }

    private func makeTempDirectory(prefix: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vibearbor-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

private struct MockOXCLikeModuleCompiler: JSModuleCompiling {
    func transform(
        source: String,
        filename: String,
        mode: JSTransformMode,
        jsxRuntime: String?,
        defineJSON: String?
    ) -> JSTransformOutput {
        // Simulates OXC workerCJS output where `import.meta` was already lowered to `__vaImportMeta`
        // but `ImportExpression` (`import("./dyn")`) remains untouched.
        JSTransformOutput(exitCode: 0, code: source)
    }

    func resolve(specifier: String, fromFile: String, options: JSResolveOptions) -> String? {
        nil
    }

    func prebundleDeps(options: PrebundleOptions) -> PrebundleReport {
        PrebundleReport(exitCode: 1, error: "unused")
    }
}

private final class LockedArgvRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [[String]] = []

    func append(_ argv: [String]) {
        lock.withLock { entries.append(argv) }
    }

    func snapshot() -> [[String]] {
        lock.withLock { entries }
    }
}

private final class MockM82URLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (Data, HTTPURLResponse))?
    private let stateLock = NSLock()
    private var isStopped = false

    static func configure(_ handler: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)) {
        lock.withLock {
            self.handler = handler
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let currentHandler = Self.lock.withLock { Self.handler }
        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            do {
                let (data, response) = try currentHandler(self.request)
                let stopped = self.stateLock.withLock { self.isStopped }
                guard !stopped else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                let stopped = self.stateLock.withLock { self.isStopped }
                guard !stopped else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        stateLock.withLock {
            isStopped = true
        }
    }
}
