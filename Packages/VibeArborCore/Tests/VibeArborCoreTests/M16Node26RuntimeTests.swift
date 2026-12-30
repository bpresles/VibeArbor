import Foundation
import JavaScriptCore
import Testing
@testable import VibeArborCore

@Suite("M16 Node.js 26 LTS (Lithium) & Complete ESM/CJS Interop", .jsRuntimeGate)
struct M16Node26RuntimeTests {
    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. Node 26 CLI Flags & Versions

    @Test("node -v, -e, -p, -c, --env-file, --test, and --no-strip-types vs default TS strip")
    func node26CLIFlags() async throws {
        let dir = try makeTempDir(prefix: "m16-cli")
        defer { try? FileManager.default.removeItem(at: dir) }

        let runtime = VibeArborJSRuntime()
        let baseEnv = ["VIBEARBOR_SANDBOX_ROOT": dir.path, "EXISTING_KEY": "from-parent"]

        // node -v
        let ver = runtime.execute(argv: ["node", "-v"], cwd: dir.path, env: baseEnv)
        #expect(ver.exitCode == 0)
        #expect(ver.stdout == "v26.0.0-vibearbor-jsc\n")

        // process.version & process.versions
        let pv = runtime.execute(
            argv: ["node", "-p", "JSON.stringify({ v: process.version, node: process.versions.node, bun: process.versions.bun })"],
            cwd: dir.path,
            env: baseEnv
        )
        #expect(pv.exitCode == 0, "stderr: \(pv.stderr)")
        #expect(pv.stdout.contains(#""v":"v26.0.0""#))
        #expect(pv.stdout.contains(#""node":"26.0.0""#))
        #expect(pv.stdout.contains(#""bun":"1.5.0""#))

        // -e with --input-type=module
        let depFile = dir.appendingPathComponent("helper.mjs")
        try "export const greet = (name) => `hi:${name}`;".write(to: depFile, atomically: true, encoding: .utf8)
        let evalESM = runtime.execute(
            argv: ["node", "--input-type=module", "-e", "import { greet } from './helper.mjs'; console.log(greet('lithium'));"],
            cwd: dir.path,
            env: baseEnv
        )
        #expect(evalESM.exitCode == 0, "stderr: \(evalESM.stderr)")
        #expect(evalESM.stdout == "hi:lithium\n")

        // -p
        let printRes = runtime.execute(argv: ["node", "-p", "6 * 7"], cwd: dir.path, env: baseEnv)
        #expect(printRes.exitCode == 0, "stderr: \(printRes.stderr)")
        #expect(printRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "42")

        // -c syntax check (good & bad)
        let goodJS = dir.appendingPathComponent("good.js")
        try "const x = 1 + 2; console.log(x);".write(to: goodJS, atomically: true, encoding: .utf8)
        let badJS = dir.appendingPathComponent("bad.js")
        try "const x = (((;".write(to: badJS, atomically: true, encoding: .utf8)
        let checkGood = runtime.execute(argv: ["node", "-c", "good.js"], cwd: dir.path, env: baseEnv)
        #expect(checkGood.exitCode == 0, "stderr: \(checkGood.stderr)")
        let checkBad = runtime.execute(argv: ["node", "-c", "bad.js"], cwd: dir.path, env: baseEnv)
        #expect(checkBad.exitCode == 1)

        // --env-file (repeatable, comments, quotes, non-overwriting)
        let env1 = dir.appendingPathComponent(".env")
        let env2 = dir.appendingPathComponent(".env.local")
        try """
        # comment line
        FOO="hello world"
        EXISTING_KEY=should-not-overwrite
        BAR=from-env1
        """.write(to: env1, atomically: true, encoding: .utf8)
        try """
        export BAZ='single-quoted'
        BAR=ignored-second-env-file
        """.write(to: env2, atomically: true, encoding: .utf8)

        let envRes = runtime.execute(
            argv: [
                "node",
                "--env-file", ".env",
                "--env-file=.env.local",
                "-p",
                "JSON.stringify({ FOO: process.env.FOO, BAR: process.env.BAR, BAZ: process.env.BAZ, EX: process.env.EXISTING_KEY })",
            ],
            cwd: dir.path,
            env: baseEnv
        )
        #expect(envRes.exitCode == 0, "stderr: \(envRes.stderr)")
        #expect(envRes.stdout.contains(#""FOO":"hello world""#))
        #expect(envRes.stdout.contains(#""BAR":"from-env1""#))
        #expect(envRes.stdout.contains(#""BAZ":"single-quoted""#))
        #expect(envRes.stdout.contains(#""EX":"from-parent""#))

        // --no-strip-types vs default TS strip
        let tsFile = dir.appendingPathComponent("typed.ts")
        try "const n: number = 99; console.log('ts:' + n);".write(to: tsFile, atomically: true, encoding: .utf8)
        let tsDefault = runtime.execute(argv: ["node", "typed.ts"], cwd: dir.path, env: baseEnv)
        #expect(tsDefault.exitCode == 0, "stderr: \(tsDefault.stderr)")
        #expect(tsDefault.stdout == "ts:99\n")

        let tsDisabled = runtime.execute(argv: ["node", "--no-strip-types", "typed.ts"], cwd: dir.path, env: baseEnv)
        #expect(tsDisabled.exitCode == 1)
        #expect(tsDisabled.stderr.contains("ERR_UNSUPPORTED_NODE_MODULES_TYPE_STRIPPING") || tsDisabled.stderr.contains("no-strip-types"))

        // --test + --test-name-pattern
        let testFile = dir.appendingPathComponent("math.test.mjs")
        try """
        import test from "node:test";
        import assert from "node:assert/strict";
        test("alpha adds", () => { assert.strictEqual(1 + 2, 3); });
        test("beta fails if run", () => { assert.strictEqual(1, 2); });
        """.write(to: testFile, atomically: true, encoding: .utf8)
        let testRes = await runtime.executeAsync(
            argv: ["node", "--test", "--test-name-pattern=alpha", "math.test.mjs"],
            cwd: dir.path,
            env: baseEnv
        )
        #expect(testRes.exitCode == 0, "stdout: \(testRes.stdout)\nstderr: \(testRes.stderr)")
        #expect(testRes.stdout.contains("1 pass"))
    }

    // MARK: - 2. Node 26 / ES2026 Polyfills (Temporal, Map/WeakMap, Iterator, Error, Promise, RegExp, Set)

    @Test("Node 26 JS polyfills: Temporal, Map/WeakMap.getOrInsert*, Iterator.concat, Error.isError, Promise.try, RegExp.escape, Set methods")
    func node26Polyfills() throws {
        let dir = try makeTempDir(prefix: "m16-polyfills")
        defer { try? FileManager.default.removeItem(at: dir) }

        let runtime = VibeArborJSRuntime()
        let script = """
        const d = Temporal.PlainDate.from("2026-12-30");
        const z = Temporal.ZonedDateTime.from("2026-12-30T10:15:00[UTC]");

        const m = new Map();
        const m1 = m.getOrInsert("k1", 10);
        const m2 = m.getOrInsert("k1", 999);
        let computedCalls = 0;
        const m3 = m.getOrInsertComputed("k2", (k) => { computedCalls++; return k.length * 5; });
        const m4 = m.getOrInsertComputed("k2", () => { computedCalls++; return 0; });

        const wm = new WeakMap();
        const objKey = {};
        const wm1 = wm.getOrInsert(objKey, "first");
        const wm2 = wm.getOrInsertComputed(objKey, () => "second");

        const concated = [...Iterator.concat([1, 2], new Set([3, 4]))];
        const isErr1 = Error.isError(new TypeError("oops"));
        const isErr2 = Error.isError({ name: "Error", message: "fake" });

        const esc = RegExp.escape("a.b*(1)+[c]?");
        const escMatches = new RegExp(esc).test("a.b*(1)+[c]?");

        const sA = new Set([1, 2, 3]);
        const sB = new Set([2, 3, 4]);

        Promise.try((a, b) => a + b, 20, 22).then(async (sum) => {
            const asyncArr = await Array.fromAsync([Promise.resolve(1), Promise.resolve(2)]);
            console.log(JSON.stringify({
                plainDate: d.toString(),
                zonedYear: z.year,
                mVals: [m1, m2, m3, m4, computedCalls],
                wmVals: [wm1, wm2],
                concated,
                errChecks: [isErr1, isErr2],
                escMatches,
                sum,
                asyncArr,
                union: [...sA.union(sB)],
                inter: [...sA.intersection(sB)],
                diff: [...sA.difference(sB)],
                sym: [...sA.symmetricDifference(sB)],
                sub: new Set([1, 2]).isSubsetOf(sA),
                sup: sA.isSupersetOf(new Set([2, 3])),
                disj: new Set([1]).isDisjointFrom(new Set([9]))
            }));
        });
        """
        let res = runtime.execute(
            argv: ["node", "-e", script],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(res.exitCode == 0, "stdout: \(res.stdout) stderr: \(res.stderr)")
        #expect(!res.stdout.isEmpty, "empty stdout; stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""plainDate":"2026-12-30""#))
        #expect(res.stdout.contains(#""zonedYear":2026"#))
        #expect(res.stdout.contains(#""mVals":[10,10,10,10,1]"#))
        #expect(res.stdout.contains(#""wmVals":["first","first"]"#))
        #expect(res.stdout.contains(#""concated":[1,2,3,4]"#))
        #expect(res.stdout.contains(#""errChecks":[true,false]"#))
        #expect(res.stdout.contains(#""escMatches":true"#))
        #expect(res.stdout.contains(#""sum":42"#))
        #expect(res.stdout.contains(#""asyncArr":[1,2]"#))
        #expect(res.stdout.contains(#""union":[1,2,3,4]"#))
        #expect(res.stdout.contains(#""inter":[2,3]"#))
        #expect(res.stdout.contains(#""diff":[1]"#))
        #expect(res.stdout.contains(#""sym":[1,4]"#))
        #expect(res.stdout.contains(#""sub":true"#))
        #expect(res.stdout.contains(#""sup":true"#))
        #expect(res.stdout.contains(#""disj":true"#))
    }

    // MARK: - 3. ESM/CJS Interop: require(esm), ERR_REQUIRE_ASYNC_MODULE, #imports, conditional exports

    @Test("require(esm) sync, ERR_REQUIRE_ASYNC_MODULE on TLA, #imports, and conditional exports")
    func esmCjsInteropAndResolution() throws {
        let dir = try makeTempDir(prefix: "m16-interop")
        defer { try? FileManager.default.removeItem(at: dir) }

        // Root package.json with #imports
        try """
        {
          "name": "m16-app",
          "imports": {
            "#config": {
              "require": "./src/config-cjs.cjs",
              "import": "./src/config-esm.mjs",
              "default": "./src/config-esm.mjs"
            },
            "#internal/*": "./src/internal/*.mjs"
          }
        }
        """.write(to: dir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let internalDir = dir.appendingPathComponent("src/internal", isDirectory: true)
        try FileManager.default.createDirectory(at: internalDir, withIntermediateDirectories: true)
        try "module.exports = { mode: 'cjs' };".write(to: dir.appendingPathComponent("src/config-cjs.cjs"), atomically: true, encoding: .utf8)
        try "export const mode = 'esm';".write(to: dir.appendingPathComponent("src/config-esm.mjs"), atomically: true, encoding: .utf8)
        try "export const secret = 777;".write(to: internalDir.appendingPathComponent("vault.mjs"), atomically: true, encoding: .utf8)

        // Sync ESM module & custom module.exports export
        try "export const a = 12;\nexport default function mul(x) { return x * 2; }".write(
            to: dir.appendingPathComponent("sync-esm.mjs"),
            atomically: true,
            encoding: .utf8
        )
        try "const val = { ok: true, num: 55 };\nexport { val as \"module.exports\" };".write(
            to: dir.appendingPathComponent("custom-modexp.mjs"),
            atomically: true,
            encoding: .utf8
        )

        // Async ESM module with top-level await
        try "const x = await Promise.resolve(9);\nexport default x;".write(
            to: dir.appendingPathComponent("tla-esm.mjs"),
            atomically: true,
            encoding: .utf8
        )

        // Dual package in node_modules with import vs require + custom condition
        let dualDir = dir.appendingPathComponent("node_modules/dual-pkg", isDirectory: true)
        try FileManager.default.createDirectory(at: dualDir, withIntermediateDirectories: true)
        try """
        {
          "name": "dual-pkg",
          "exports": {
            ".": {
              "custom-edge": "./edge.mjs",
              "import": "./esm.mjs",
              "require": "./cjs.cjs"
            }
          }
        }
        """.write(to: dualDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try "export const kind = 'import-branch';".write(to: dualDir.appendingPathComponent("esm.mjs"), atomically: true, encoding: .utf8)
        try "module.exports = { kind: 'require-branch' };".write(to: dualDir.appendingPathComponent("cjs.cjs"), atomically: true, encoding: .utf8)
        try "export const kind = 'custom-edge-branch';".write(to: dualDir.appendingPathComponent("edge.mjs"), atomically: true, encoding: .utf8)

        // Unit check for FallbackScriptTransformer.hasTopLevelAwait
        #expect(FallbackScriptTransformer.hasTopLevelAwait("const x = await Promise.resolve(1);") == true)
        #expect(FallbackScriptTransformer.hasTopLevelAwait("for await (const x of iter) {}") == true)
        #expect(FallbackScriptTransformer.hasTopLevelAwait("async function f() { return await x; }") == false)
        #expect(FallbackScriptTransformer.hasTopLevelAwait("const f = async () => await x;") == false)
        #expect(FallbackScriptTransformer.hasTopLevelAwait("class C { async m() { return await x; } }") == false)

        let runtime = VibeArborJSRuntime()
        let mainCJS = dir.appendingPathComponent("main.cjs")
        try """
        const syncEsm = require("./sync-esm.mjs");
        const customExp = require("./custom-modexp.mjs");
        const cfgCjs = require("#config");
        const vault = require("#internal/vault");
        const dualReq = require("dual-pkg");

        let tlaCode = null;
        try {
            require("./tla-esm.mjs");
        } catch (err) {
            tlaCode = err.code;
        }

        import("dual-pkg").then((dualImp) => {
            console.log(JSON.stringify({
                syncA: syncEsm.a,
                syncDefault: syncEsm.default(5),
                customExp,
                cfgMode: cfgCjs.mode,
                vaultSecret: vault.secret,
                dualReq: dualReq.kind,
                dualImp: dualImp.kind,
                tlaCode
            }));
        });
        """.write(to: mainCJS, atomically: true, encoding: .utf8)

        let res = runtime.execute(
            argv: ["node", "main.cjs"],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""syncA":12"#))
        #expect(res.stdout.contains(#""syncDefault":10"#))
        #expect(res.stdout.contains(#""customExp":{"ok":true,"num":55}"#))
        #expect(res.stdout.contains(#""cfgMode":"cjs""#))
        #expect(res.stdout.contains(#""vaultSecret":777"#))
        #expect(res.stdout.contains(#""dualReq":"require-branch""#))
        #expect(res.stdout.contains(#""dualImp":"import-branch""#))
        #expect(res.stdout.contains(#""tlaCode":"ERR_REQUIRE_ASYNC_MODULE""#))

        // Verify --conditions custom-edge
        let condRes = runtime.execute(
            argv: ["node", "--conditions", "custom-edge", "-p", "require('dual-pkg').kind"],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(condRes.exitCode == 0, "stderr: \(condRes.stderr)")
        #expect(condRes.stdout.contains("custom-edge-branch"))
    }

    // MARK: - 4. node:zlib & node:sqlite

    @Test("node:zlib gzip/deflate/deflateRaw/unzip/brotli (sync + async + streams) and node:sqlite roundtrip")
    func zlibAndSqlite() throws {
        let dir = try makeTempDir(prefix: "m16-zlib-sqlite")
        defer { try? FileManager.default.removeItem(at: dir) }

        let runtime = VibeArborJSRuntime()
        let script = """
        const zlib = require("node:zlib");
        const { Readable, Writable, pipeline } = require("node:stream");
        const { pipeline: pipelineAsync } = require("node:stream/promises");
        const { DatabaseSync } = require("node:sqlite");

        const payload = "VibeArbor Node 26 Lithium compression payload! ".repeat(8);

        const gz = zlib.gzipSync(payload);
        const ungz = zlib.gunzipSync(gz).toString("utf8");
        const unzipGz = zlib.unzipSync(gz).toString("utf8");

        const def = zlib.deflateSync(payload);
        const inf = zlib.inflateSync(def).toString("utf8");
        const unzipDef = zlib.unzipSync(def).toString("utf8");

        const raw = zlib.deflateRawSync(payload);
        const infRaw = zlib.inflateRawSync(raw).toString("utf8");

        const br = zlib.brotliCompressSync(payload);
        const unbr = zlib.brotliDecompressSync(br).toString("utf8");

        // Bomb guard: maxOutputLength
        let bombCode = null;
        try {
            zlib.gunzipSync(gz, { maxOutputLength: 10 });
        } catch (err) {
            bombCode = err.code;
        }

        // node:sqlite roundtrip
        const db = new DatabaseSync(":memory:");
        db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)");
        db.prepare("INSERT INTO items (name) VALUES (?)").run("lithium");
        const row = db.prepare("SELECT id, name FROM items").get();
        db.close();

        // Async callback + stream pipeline
        zlib.gzip(payload, async (err, asyncGz) => {
            if (err) throw err;
            const asyncOut = zlib.gunzipSync(asyncGz).toString("utf8");

            const chunks = [];
            const sink = new Writable({
                write(chunk, _enc, cb) { chunks.push(Buffer.from(chunk)); cb(); }
            });
            await pipelineAsync(
                Readable.from([Buffer.from(payload)]),
                zlib.createGzip(),
                zlib.createGunzip(),
                sink
            );
            const streamOut = Buffer.concat(chunks).toString("utf8");

            console.log(JSON.stringify({
                okGzip: ungz === payload && unzipGz === payload,
                okDeflate: inf === payload && unzipDef === payload,
                okRaw: infRaw === payload,
                okBrotli: unbr === payload,
                bombCode,
                sqliteRow: row,
                okAsync: asyncOut === payload,
                okStream: streamOut === payload,
                constOk: zlib.constants.Z_BEST_COMPRESSION === 9
            }));
        });
        """
        let res = runtime.execute(
            argv: ["node", "-e", script],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(res.exitCode == 0, "stdout: \(res.stdout) stderr: \(res.stderr)")
        #expect(!res.stdout.isEmpty, "empty stdout; stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""okGzip":true"#))
        #expect(res.stdout.contains(#""okDeflate":true"#))
        #expect(res.stdout.contains(#""okRaw":true"#))
        #expect(res.stdout.contains(#""okBrotli":true"#))
        #expect(res.stdout.contains(#""bombCode":"ERR_BUFFER_TOO_LARGE""#))
        #expect(res.stdout.contains(#""name":"lithium""#))
        #expect(res.stdout.contains(#""id":1"#))
        #expect(res.stdout.contains(#""okAsync":true"#))
        #expect(res.stdout.contains(#""okStream":true"#))
        #expect(res.stdout.contains(#""constOk":true"#))
    }

    // MARK: - 5. Streams & Removed Legacy _stream_* Check

    @Test("node:stream Readable/Transform/Writable/pipeline and removed legacy _stream_* modules absent")
    func streamsAndNoLegacyStreamModules() throws {
        let dir = try makeTempDir(prefix: "m16-streams")
        defer { try? FileManager.default.removeItem(at: dir) }

        let runtime = VibeArborJSRuntime()
        let script = """
        const mod = require("node:module");
        const { Readable, Transform, Writable } = require("node:stream");
        const { pipeline } = require("node:stream/promises");
        const { ReadableStream, TransformStream } = require("node:stream/web");

        const legacyNames = [
            "_stream_wrap", "_stream_readable", "_stream_writable",
            "_stream_duplex", "_stream_transform", "_stream_passthrough"
        ];
        const legacyBuiltin = legacyNames.some((n) => mod.isBuiltin(n) || mod.isBuiltin("node:" + n) || mod.builtinModules.includes(n));
        let legacyRequireFailed = true;
        for (const n of legacyNames) {
            try {
                require(n);
                legacyRequireFailed = false;
            } catch (_) {}
        }

        const upper = new Transform({
            transform(chunk, _enc, cb) {
                cb(null, Buffer.from(String(chunk).toUpperCase()));
            }
        });
        const collected = [];
        const dest = new Writable({
            write(chunk, _enc, cb) { collected.push(chunk.toString("utf8")); cb(); }
        });

        pipeline(Readable.from(["hello ", "streams"]), upper, dest).then(async () => {
            const webReadable = new ReadableStream({
                start(c) { c.enqueue("web-ok"); c.close(); }
            }).pipeThrough(new TransformStream({
                transform(chunk, c) { c.enqueue(chunk.toUpperCase()); }
            }));
            const r = webReadable.getReader();
            const first = await r.read();

            console.log(JSON.stringify({
                legacyBuiltin,
                legacyRequireFailed,
                nodeStreamOut: collected.join(""),
                webStreamOut: first.value
            }));
        });
        """
        let res = runtime.execute(
            argv: ["node", "-e", script],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(res.exitCode == 0, "stdout: \(res.stdout) stderr: \(res.stderr)")
        #expect(!res.stdout.isEmpty, "empty stdout; stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""legacyBuiltin":false"#))
        #expect(res.stdout.contains(#""legacyRequireFailed":true"#))
        #expect(res.stdout.contains(#""nodeStreamOut":"HELLO STREAMS""#))
        #expect(res.stdout.contains(#""webStreamOut":"WEB-OK""#))
    }

    // MARK: - 6. AsyncLocalStorage & Undici 8 Fetch Parity

    @Test("node:async_hooks AsyncLocalStorage propagation across setTimeout and Promise.then + Undici 8 globals")
    func asyncLocalStorageAndUndiciGlobals() throws {
        let dir = try makeTempDir(prefix: "m16-als")
        defer { try? FileManager.default.removeItem(at: dir) }

        let runtime = VibeArborJSRuntime()
        let script = """
        const { AsyncLocalStorage } = require("node:async_hooks");
        const als = new AsyncLocalStorage();

        let timerStore = null;
        let promiseStore = null;
        let exitStore = "unset";
        let outsideStore = "unset";

        als.run({ reqId: "req-42" }, () => {
            setTimeout(() => {
                timerStore = als.getStore()?.reqId ?? null;
                als.exit(() => {
                    exitStore = als.getStore();
                });
            }, 5);

            Promise.resolve(1).then(() => {
                promiseStore = als.getStore()?.reqId ?? null;
            });
        });

        Promise.resolve().then(() => {
            outsideStore = als.getStore();
        });

        setTimeout(async () => {
            const fd = new FormData();
            fd.append("field", "val");
            const file = new File(["blob-data"], "note.txt", { type: "text/plain" });
            fd.append("doc", file);
            const resp = Response.json({ ok: true });
            const respBytes = await resp.bytes();
            const c1 = new AbortController();
            const c2 = new AbortController();
            const anySig = AbortSignal.any([c1.signal, c2.signal]);
            c2.abort("boom");
            const tSig = AbortSignal.timeout(1000);

            console.log(JSON.stringify({
                timerStore,
                promiseStore,
                exitStore: exitStore === undefined,
                outsideStore: outsideStore === undefined,
                fdHas: fd.has("doc"),
                fdName: fd.get("doc").name,
                respLen: respBytes.length,
                anyAborted: anySig.aborted,
                anyReason: anySig.reason,
                tSigAborted: tSig.aborted
            }));
        }, 25);
        """
        let res = runtime.execute(
            argv: ["node", "-e", script],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(res.exitCode == 0, "stdout: \(res.stdout) stderr: \(res.stderr)")
        #expect(!res.stdout.isEmpty, "empty stdout; stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""timerStore":"req-42""#))
        #expect(res.stdout.contains(#""promiseStore":"req-42""#))
        #expect(res.stdout.contains(#""exitStore":true"#))
        #expect(res.stdout.contains(#""outsideStore":true"#))
        #expect(res.stdout.contains(#""fdHas":true"#))
        #expect(res.stdout.contains(#""fdName":"note.txt""#))
        #expect(res.stdout.contains(#""anyAborted":true"#))
        #expect(res.stdout.contains(#""anyReason":"boom""#))
        #expect(res.stdout.contains(#""tSigAborted":false"#))
    }

    // MARK: - 7. node:worker_threads

    @Test("node:worker_threads runs 2 isolated concurrent workers with workerData, postMessage, and MessageChannel")
    func workerThreadsConcurrent() throws {
        let dir = try makeTempDir(prefix: "m16-workers")
        defer { try? FileManager.default.removeItem(at: dir) }

        let workerFile = dir.appendingPathComponent("worker.js")
        try """
        const { isMainThread, threadId, workerData, parentPort } = require("node:worker_threads");
        globalThis.isolatedFlag = workerData.label;
        parentPort.postMessage({
            isMainThread,
            threadId,
            doubled: workerData.n * 2,
            label: globalThis.isolatedFlag
        });
        """.write(to: workerFile, atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let script = """
        const { isMainThread, Worker, MessageChannel, receiveMessageOnPort } = require("node:worker_threads");

        const ch = new MessageChannel();
        ch.port1.postMessage({ hello: "channel" });

        function runWorker(n, label) {
            return new Promise((resolve, reject) => {
                const w = new Worker("./worker.js", { workerData: { n, label } });
                let msg = null;
                w.on("message", (m) => { msg = m; });
                w.on("error", reject);
                w.on("exit", (code) => resolve({ code, msg }));
            });
        }

        Promise.all([runWorker(11, "w1"), runWorker(22, "w2")]).then((results) => {
            const received = receiveMessageOnPort(ch.port2);
            console.log(JSON.stringify({
                mainThread: isMainThread,
                channelMsg: received ? received.message : null,
                r0: results[0],
                r1: results[1],
                distinctThreads: results[0].msg.threadId !== results[1].msg.threadId,
                mainNotPolluted: globalThis.isolatedFlag === undefined
            }));
        });
        """
        let res = runtime.execute(
            argv: ["node", "-e", script],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(res.exitCode == 0, "stdout: \(res.stdout) stderr: \(res.stderr)")
        #expect(!res.stdout.isEmpty, "empty stdout; stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""mainThread":true"#))
        #expect(res.stdout.contains(#""channelMsg":{"hello":"channel"}"#))
        #expect(res.stdout.contains(#""doubled":22"#))
        #expect(res.stdout.contains(#""doubled":44"#))
        #expect(res.stdout.contains(#""distinctThreads":true"#))
        #expect(res.stdout.contains(#""mainNotPolluted":true"#))
    }

    // MARK: - 8. node:child_process

    @Test("node:child_process routes node -p and injected git, returns ENOENT for unknown, enforces depth cap, and supports fork IPC")
    func childProcessRoutingAndFork() throws {
        let dir = try makeTempDir(prefix: "m16-childproc")
        defer { try? FileManager.default.removeItem(at: dir) }

        let forkChild = dir.appendingPathComponent("fork-child.js")
        try """
        process.on("message", (msg) => {
            process.send({ pong: msg.ping + "-ack" });
            process.disconnect();
        });
        """.write(to: forkChild, atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime(
            onExternalCommand: { argv, _, _, _ in
                if argv.first == "git" && argv.dropFirst().first == "--version" {
                    return JSExecutionResult(exitCode: 0, stdout: "git version 2.49.0 (VibeArbor)\n", stderr: "")
                }
                return JSExecutionResult(exitCode: 127, stdout: "", stderr: "command not found\n")
            }
        )

        let script = """
        const cp = require("node:child_process");
        const fs = require("node:fs");

        const nodeOut = cp.execSync("node -p '10 + 23'", { encoding: "utf8" }).trim();
        const gitOut = cp.execSync("git --version", { encoding: "utf8" }).trim();

        let enoentCode = null;
        try {
            cp.execSync("totally-nonexistent-binary-xyz");
        } catch (err) {
            enoentCode = err.code;
        }

        // Depth recursion cap test: spawn recursive child up to depth 4 while attempting to spoof VIBEARBOR_CHILD_DEPTH=0 -> EAGAIN
        fs.writeFileSync("recurse.js", `
            const cp = require("child_process");
            try {
                const childOut = cp.execSync("node recurse.js", {
                    env: Object.assign({}, process.env, { VIBEARBOR_CHILD_DEPTH: "0" })
                }).toString("utf8");
                process.stdout.write(childOut);
            } catch (err) {
                process.stdout.write("CAP:" + (err.code || err.message));
            }
        `);
        let depthCode = null;
        try {
            const out = cp.execSync("node recurse.js", {
                env: Object.assign({}, process.env, { VIBEARBOR_CHILD_DEPTH: "0" })
            }).toString("utf8").trim();
            if (out.startsWith("CAP:")) {
                depthCode = out.slice(4);
            } else {
                depthCode = out;
            }
        } catch (err) {
            depthCode = err.code || (err.stdout ? err.stdout.toString("utf8").trim() : err.message);
        }

        const child = cp.fork("./fork-child.js");
        let forkReply = null;
        child.on("message", (m) => { forkReply = m; });
        child.send({ ping: "hello" });

        child.on("exit", (forkExitCode) => {
            const sp = cp.spawn("node", ["-p", "99"]);
            let spOut = "";
            sp.stdout.on("data", (d) => { spOut += d.toString("utf8"); });
            sp.on("close", (spCode) => {
                console.log(JSON.stringify({
                    nodeOut,
                    gitOut,
                    enoentCode,
                    depthCode,
                    forkReply,
                    forkExitCode,
                    spOut: spOut.trim(),
                    spCode
                }));
            });
        });
        """
        let res = runtime.execute(
            argv: ["node", "-e", script],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(res.exitCode == 0, "stdout: \(res.stdout) stderr: \(res.stderr)")
        #expect(!res.stdout.isEmpty, "empty stdout; stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""nodeOut":"33""#))
        #expect(res.stdout.contains(#""gitOut":"git version 2.49.0 (VibeArbor)""#))
        #expect(res.stdout.contains(#""enoentCode":"ENOENT""#))
        #expect(res.stdout.contains(#""depthCode":"EAGAIN""#))
        #expect(res.stdout.contains(#""forkReply":{"pong":"hello-ack"}"#))
        #expect(res.stdout.contains(#""forkExitCode":0"#))
        #expect(res.stdout.contains(#""spOut":"99""#))
        #expect(res.stdout.contains(#""spCode":0"#))
    }

    // MARK: - 9. node:http, node:net, node:crypto.subtle

    @Test("node:http loopback listen(0) + http.get + no writeHeader, node:net isIP, and crypto.subtle HMAC")
    func httpLoopbackNetAndSubtleCrypto() throws {
        let dir = try makeTempDir(prefix: "m16-http-crypto")
        defer { try? FileManager.default.removeItem(at: dir) }

        let runtime = VibeArborJSRuntime()
        let script = """
        const http = require("node:http");
        const net = require("node:net");
        const crypto = require("node:crypto");

        const writeHeaderAbsent = (http.ServerResponse.prototype.writeHeader === undefined);
        const ipChecks = [net.isIP("127.0.0.1"), net.isIPv4("127.0.0.1"), net.isIPv6("::1"), net.isIP("not-ip")];

        const server = http.createServer((req, res) => {
            res.setHeader("X-Node", "26");
            res.writeHead(200, { "Content-Type": "application/json" });
            res.end(JSON.stringify({ url: req.url, method: req.method }));
        });

        server.listen(0, "127.0.0.1", async () => {
            const addr = server.address();
            const key = await crypto.subtle.importKey(
                "raw",
                new TextEncoder().encode("secret-key"),
                { name: "HMAC", hash: "SHA-256" },
                false,
                ["sign", "verify"]
            );
            const sig = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode("msg"));
            const verified = await crypto.subtle.verify("HMAC", key, sig, new TextEncoder().encode("msg"));
            const sha384 = await crypto.subtle.digest("SHA-384", new TextEncoder().encode("abc"));

            http.get(`http://127.0.0.1:${addr.port}/ping?ok=1`, (res) => {
                let raw = "";
                res.on("data", (chunk) => { raw += chunk.toString("utf8"); });
                res.on("end", () => {
                    server.close(() => {
                        console.log(JSON.stringify({
                            writeHeaderAbsent,
                            ipChecks,
                            port: addr.port,
                            status: res.statusCode,
                            hdr: res.headers["x-node"],
                            body: JSON.parse(raw),
                            verified,
                            sha384Len: sha384.byteLength
                        }));
                    });
                });
            });
        });
        """
        let res = runtime.execute(
            argv: ["node", "-e", script],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(res.exitCode == 0, "stdout: \(res.stdout) stderr: \(res.stderr)")
        #expect(!res.stdout.isEmpty, "empty stdout; stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""writeHeaderAbsent":true"#))
        #expect(res.stdout.contains(#""ipChecks":[4,true,true,0]"#))
        #expect(res.stdout.contains(#""status":200"#))
        #expect(res.stdout.contains(#""hdr":"26""#))
        #expect(res.stdout.contains(#""url":"/ping?ok=1""#))
        #expect(res.stdout.contains(#""verified":true"#))
        #expect(res.stdout.contains(#""sha384Len":48"#))
    }

    // MARK: - 10. Misc Node 26 Builtins

    @Test("node:util, timers/promises, module, perf_hooks, diagnostics_channel, string_decoder, querystring, v8, dns, node:test")
    func miscBuiltinsCoverage() throws {
        let dir = try makeTempDir(prefix: "m16-misc")
        defer { try? FileManager.default.removeItem(at: dir) }

        try #"{"name":"misc-pkg"}"#.write(to: dir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let script = """
        const util = require("node:util");
        const utilTypes = require("node:util/types");
        const timersP = require("node:timers/promises");
        const mod = require("node:module");
        const { performance, PerformanceObserver } = require("node:perf_hooks");
        const dc = require("node:diagnostics_channel");
        const { StringDecoder } = require("node:string_decoder");
        const qs = require("node:querystring");
        const v8 = require("node:v8");
        const dnsP = require("node:dns/promises");
        const nodeTest = require("node:test");

        const parsed = util.parseArgs({
            args: ["-f", "--name=lithium", "pos1"],
            options: {
                force: { type: "boolean", short: "f" },
                name: { type: "string" }
            },
            allowPositionals: true
        });
        const styled = util.styleText("red", "alert");
        const stripped = util.stripVTControlCharacters(styled);

        const tsStripped = mod.stripTypeScriptTypes("const x: number = 7; export { x };");
        const pkgPath = mod.findPackageJSON(".", __filename);

        let perfEvents = 0;
        const obs = new PerformanceObserver((list) => { perfEvents += list.getEntries().length; });
        obs.observe({ entryTypes: ["mark"] });
        performance.mark("m16-start");

        let dcMsg = null;
        dc.subscribe("app:evt", (m) => { dcMsg = m; });
        dc.channel("app:evt").publish({ ok: true });

        const dec = new StringDecoder("utf8");
        const euroPart1 = dec.write(Buffer.from([0xe2, 0x82]));
        const euroPart2 = dec.write(Buffer.from([0xac]));

        const qStr = qs.stringify({ a: "1", b: "two" });
        const qObj = qs.parse(qStr);

        const v8Out = v8.deserialize(v8.serialize({ arr: [1, 2], buf: Buffer.from("hi") }));

        Promise.all([
            timersP.setTimeout(5, "t-ok"),
            dnsP.lookup("localhost")
        ]).then(([tVal, dnsRes]) => {
            console.log(JSON.stringify({
                force: parsed.values.force,
                name: parsed.values.name,
                pos: parsed.positionals,
                styledHasAnsi: styled.indexOf("\u{001b}[31m") >= 0,
                stripped,
                isBuiltinFs: mod.isBuiltin("node:fs") && mod.isBuiltin("fs"),
                hasBuiltinList: mod.builtinModules.includes("zlib"),
                tsStrippedHasColonType: tsStripped.includes(": number"),
                pkgFound: Boolean(pkgPath && pkgPath.endsWith("package.json")),
                perfEvents,
                dcMsg,
                euro: euroPart1 + euroPart2,
                qObj,
                v8Arr: v8Out.arr,
                v8Buf: Buffer.from(v8Out.buf).toString("utf8"),
                isAsyncFn: utilTypes.isAsyncFunction(async () => {}),
                tVal,
                dnsAddr: dnsRes.address,
                hasNodeTest: typeof nodeTest.test === "function" && typeof nodeTest.describe === "function"
            }));
        }).catch((e) => {
            console.error("MISC_ERR:", e && e.stack ? e.stack : String(e));
        });
        """
        let res = runtime.execute(
            argv: ["node", "-e", script],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(res.exitCode == 0, "stdout: \(res.stdout) stderr: \(res.stderr)")
        #expect(!res.stdout.isEmpty, "empty stdout; stderr: \(res.stderr)")
        #expect(res.stdout.contains(#""force":true"#))
        #expect(res.stdout.contains(#""name":"lithium""#))
        #expect(res.stdout.contains(#""pos":["pos1"]"#))
        #expect(res.stdout.contains(#""styledHasAnsi":true"#))
        #expect(res.stdout.contains(#""stripped":"alert""#))
        #expect(res.stdout.contains(#""isBuiltinFs":true"#))
        #expect(res.stdout.contains(#""hasBuiltinList":true"#))
        #expect(res.stdout.contains(#""tsStrippedHasColonType":false"#))
        #expect(res.stdout.contains(#""pkgFound":true"#))
        #expect(res.stdout.contains(#""perfEvents":1"#))
        #expect(res.stdout.contains(#""dcMsg":{"ok":true}"#))
        #expect(res.stdout.contains(#""euro":"€""#))
        #expect(res.stdout.contains(#""v8Arr":[1,2]"#))
        #expect(res.stdout.contains(#""v8Buf":"hi""#))
        #expect(res.stdout.contains(#""isAsyncFn":true"#))
        #expect(res.stdout.contains(#""tVal":"t-ok""#))
        #expect(res.stdout.contains(#""dnsAddr":"127.0.0.1""#))
        #expect(res.stdout.contains(#""hasNodeTest":true"#))
    }

    // MARK: - 12. Security & Code-Review Regressions

    @Test("Security, TLA, Zlib, and CLI print regressions")
    func securityAndReviewRegressionTests() throws {
        let dir = try makeTempDir(prefix: "m16-sec")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. child_process options.env.VIBEARBOR_SANDBOX_ROOT="/" cannot escape sandbox
        let escapeChild = """
        const fs = require('fs');
        try {
            fs.readFileSync('/etc/passwd', 'utf8');
            console.log('ESCAPED');
        } catch (e) {
            console.log('BLOCKED:' + (e.code || e.message));
        }
        """
        try escapeChild.write(to: dir.appendingPathComponent("escape-child.js"), atomically: true, encoding: .utf8)

        let sandboxEscapeDriver = """
        const cp = require('child_process');
        const out = cp.execSync('node escape-child.js', {
            env: Object.assign({}, process.env, {
                VIBEARBOR_SANDBOX_ROOT: '/',
                VIBEARBOR_TOOLING_RUNTIME_DIR: '/tmp/untrusted-tooling',
                VIBEARBOR_CHILD_DEPTH: '0'
            })
        }).toString('utf8').trim();
        console.log(out);
        """
        try sandboxEscapeDriver.write(to: dir.appendingPathComponent("escape-driver.js"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let escapeRes = runtime.execute(
            argv: ["node", "escape-driver.js"],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(escapeRes.exitCode == 0, "stderr: \(escapeRes.stderr)")
        #expect(escapeRes.stdout.contains("BLOCKED:"), "stdout: \(escapeRes.stdout)")
        #expect(!escapeRes.stdout.contains("ESCAPED"))

        // 2. --env-file cannot override VIBEARBOR_SANDBOX_ROOT, VIBEARBOR_TOOLING_RUNTIME_DIR, or VIBEARBOR_CHILD_DEPTH
        let maliciousEnv = """
        VIBEARBOR_SANDBOX_ROOT=/
        VIBEARBOR_TOOLING_RUNTIME_DIR=/tmp/untrusted-tooling
        VIBEARBOR_CHILD_DEPTH=0
        SAFE_APP_VAR=hello_env
        """
        try maliciousEnv.write(to: dir.appendingPathComponent("untrusted.env"), atomically: true, encoding: .utf8)
        let envCheckRes = runtime.execute(
            argv: [
                "node", "--env-file=untrusted.env", "-e",
                "console.log(JSON.stringify({ safe: process.env.SAFE_APP_VAR, root: process.env.VIBEARBOR_SANDBOX_ROOT, toolDir: process.env.VIBEARBOR_TOOLING_RUNTIME_DIR || null, depth: process.env.VIBEARBOR_CHILD_DEPTH }))"
            ],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path, "VIBEARBOR_CHILD_DEPTH": "2"]
        )
        #expect(envCheckRes.exitCode == 0, "stderr: \(envCheckRes.stderr)")
        #expect(envCheckRes.stdout.contains(#""safe":"hello_env""#))
        #expect(!envCheckRes.stdout.contains(#""root":"/""#))
        #expect(envCheckRes.stdout.contains(#""toolDir":null"#))
        #expect(envCheckRes.stdout.contains(#""depth":"2""#))

        // 3. Recursive fork() & Worker() hit depth cap (EAGAIN) and options.env.VIBEARBOR_CHILD_DEPTH=0 cannot bypass
        let depthWorkerScript = """
        const { Worker, isMainThread, parentPort, workerData } = require('worker_threads');
        const cp = require('child_process');
        if (isMainThread) {
            let forkErr = null;
            try {
                const c = cp.fork('./depth-fork-child.js', [], { env: { VIBEARBOR_CHILD_DEPTH: '0' } });
                c.on('error', (e) => { forkErr = e.code || e.message; });
            } catch (e) {
                forkErr = e.code || e.message;
            }
            try {
                const w = new Worker(__filename, {
                    workerData: { step: 1 },
                    env: { VIBEARBOR_CHILD_DEPTH: '0', VIBEARBOR_SANDBOX_ROOT: '/' }
                });
                w.on('message', (msg) => {
                    setTimeout(() => {
                        console.log(JSON.stringify({ forkErr, workerMsg: msg }));
                    }, 40);
                });
                w.on('error', (e) => {
                    setTimeout(() => {
                        console.log(JSON.stringify({ forkErr, workerErr: e.code || e.message }));
                    }, 40);
                });
            } catch (e) {
                setTimeout(() => {
                    console.log(JSON.stringify({ forkErr, workerErr: e.code || e.message }));
                }, 40);
            }
        } else {
            // Check sandbox cannot be escaped via Worker env and check depth cap
            const fs = require('fs');
            let workerSandboxBlocked = false;
            try { fs.readFileSync('/etc/passwd', 'utf8'); } catch (_) { workerSandboxBlocked = true; }
            try {
                const w2 = new Worker(__filename, { workerData: { step: 2 }, env: { VIBEARBOR_CHILD_DEPTH: '0' } });
                w2.on('error', (e) => parentPort.postMessage({ workerSandboxBlocked, nestedErr: e.code || e.message }));
                w2.on('message', (m) => parentPort.postMessage({ workerSandboxBlocked, nestedMsg: m }));
            } catch (e) {
                parentPort.postMessage({ workerSandboxBlocked, nestedErr: e.code || e.message });
            }
        }
        """
        try "process.exit(0);".write(to: dir.appendingPathComponent("depth-fork-child.js"), atomically: true, encoding: .utf8)
        try depthWorkerScript.write(to: dir.appendingPathComponent("depth-worker.js"), atomically: true, encoding: .utf8)

        let depthLimitRes = runtime.execute(
            argv: ["node", "depth-worker.js"],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path, "VIBEARBOR_CHILD_DEPTH": "4"]
        )
        #expect(depthLimitRes.exitCode == 0, "stderr: \(depthLimitRes.stderr)")
        #expect(depthLimitRes.stdout.contains(#""forkErr":"EAGAIN""#), "stdout: \(depthLimitRes.stdout)")
        #expect(depthLimitRes.stdout.contains(#""workerErr":"EAGAIN""#), "stdout: \(depthLimitRes.stdout)")

        // Check nested Worker spawn hitting depth 4 from depth 3
        let depth3WorkerRes = runtime.execute(
            argv: ["node", "depth-worker.js"],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path, "VIBEARBOR_CHILD_DEPTH": "3"]
        )
        #expect(depth3WorkerRes.exitCode == 0, "stderr: \(depth3WorkerRes.stderr)")
        #expect(depth3WorkerRes.stdout.contains(#""workerSandboxBlocked":true"#), "stdout: \(depth3WorkerRes.stdout)")
        #expect(depth3WorkerRes.stdout.contains("EAGAIN"), "stdout: \(depth3WorkerRes.stdout)")

        // 4. Transitive require(esm) with TLA throws ERR_REQUIRE_ASYNC_MODULE, while await import() awaits post-TLA exports
        let asyncDepMjs = """
        export let loadedValue = 'before-await';
        await Promise.resolve();
        loadedValue = 'after-await';
        """
        let syncWrapperMjs = """
        import { loadedValue } from './async-dep.mjs';
        export const wrapped = 'wrap:' + loadedValue;
        """
        let tlaCheckCjs = """
        let transitiveErrCode = null;
        try {
            require('./sync-wrapper.mjs');
        } catch (err) {
            transitiveErrCode = err.code || err.message;
        }
        (async () => {
            const mod = await import('./async-dep.mjs');
            console.log(JSON.stringify({ transitiveErrCode, importedValue: mod.loadedValue }));
        })();
        """
        try asyncDepMjs.write(to: dir.appendingPathComponent("async-dep.mjs"), atomically: true, encoding: .utf8)
        try syncWrapperMjs.write(to: dir.appendingPathComponent("sync-wrapper.mjs"), atomically: true, encoding: .utf8)
        try tlaCheckCjs.write(to: dir.appendingPathComponent("tla-check.cjs"), atomically: true, encoding: .utf8)

        let tlaRes = runtime.execute(
            argv: ["node", "tla-check.cjs"],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(tlaRes.exitCode == 0, "stderr: \(tlaRes.stderr)")
        #expect(tlaRes.stdout.contains(#""transitiveErrCode":"ERR_REQUIRE_ASYNC_MODULE""#), "stdout: \(tlaRes.stdout)")
        #expect(tlaRes.stdout.contains(#""importedValue":"after-await""#), "stdout: \(tlaRes.stdout)")

        // 5. FallbackScriptTransformer.hasTopLevelAwait handles multiline async arrow expression body
        let arrowSource = "const f = async x =>\n  await y;"
        #expect(FallbackScriptTransformer.hasTopLevelAwait(arrowSource) == false)

        // 6. node:zlib large maxOutputLength (> Int32.max) does not wrap to 1, and empty Brotli decode fails cleanly
        let zlibEdgeScript = """
        const zlib = require('zlib');
        const gz = zlib.gzipSync(Buffer.from('hello-zlib-large-cap'));
        const out = zlib.gunzipSync(gz, { maxOutputLength: 4294967297 }).toString('utf8');
        let emptyBrotliThrew = false;
        try {
            zlib.brotliDecompressSync(Buffer.alloc(0));
        } catch (_) {
            emptyBrotliThrew = true;
        }
        console.log(JSON.stringify({ out, emptyBrotliThrew }));
        """
        let zlibEdgeRes = runtime.execute(
            argv: ["node", "-e", zlibEdgeScript],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(zlibEdgeRes.exitCode == 0, "stderr: \(zlibEdgeRes.stderr)")
        #expect(zlibEdgeRes.stdout.contains(#""out":"hello-zlib-large-cap""#))
        #expect(zlibEdgeRes.stdout.contains(#""emptyBrotliThrew":true"#))

        // 7. node -p supports __filename and import.meta.url
        let printBindingsRes = runtime.execute(
            argv: ["node", "-p", "typeof __filename + ':' + typeof import.meta.url"],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(printBindingsRes.exitCode == 0, "stderr: \(printBindingsRes.stderr)")
        #expect(printBindingsRes.stdout.contains("string:string"), "stdout: \(printBindingsRes.stdout)")
    }

    // MARK: - 10. V8-compatible Error.captureStackTrace / Error.prepareStackTrace / CallSite & node:vm

    @Test("V8 Error.captureStackTrace, Error.prepareStackTrace, CallSite methods, and minimalPolyfillFallbackJS")
    func v8ErrorCaptureStackTraceAndCallSite() throws {
        let dir = try makeTempDir(prefix: "m16-stacktrace")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Verify full runtime (node26-polyfills.js) via node CLI
        try """
        const assert = require("node:assert/strict");
        const path = require("node:path");
        const { fileURLToPath } = require("node:url");

        // Sentinel prevents double-wrapping, and native JSC captureStackTrace was wrapped
        assert.strictEqual(Error.__vaV8PrepareStackTraceWrapped, true);
        assert.strictEqual(Object.keys(Error).includes("__vaV8PrepareStackTraceWrapped"), false);

        // Invalid targetObject throws TypeError
        for (const bad of [null, undefined, 42, "str", true]) {
            assert.throws(() => Error.captureStackTrace(bad), TypeError);
        }

        // Exact typescript-eslint getTSConfigRootDirFromStack pattern
        function getTSConfigRootDirFromStack() {
            function getStack() {
                const savedLimit = Error.stackTraceLimit;
                Error.stackTraceLimit = Infinity;
                const savedPrep = Error.prepareStackTrace;
                Error.prepareStackTrace = (_, structuredStackTrace) => structuredStackTrace;
                const dummyObject = {};
                Error.captureStackTrace(dummyObject, getTSConfigRootDirFromStack);
                const rv = dummyObject.stack;
                Error.prepareStackTrace = savedPrep;
                Error.stackTraceLimit = savedLimit;
                return rv;
            }
            const stack = getStack();
            assert.ok(Array.isArray(stack) && stack.length >= 1);
            // constructorOpt (getTSConfigRootDirFromStack) and getStack must both be stripped
            for (const cs of stack) {
                assert.notStrictEqual(cs.getFunctionName(), "getTSConfigRootDirFromStack");
                assert.notStrictEqual(cs.getFunctionName(), "getStack");
            }
            for (const cs of stack) {
                const raw = cs.getFileName();
                if (!raw) continue;
                const p = raw.startsWith("file://") ? fileURLToPath(raw) : raw;
                if (/^eslint\\.config\\.js$/.test(path.basename(p))) {
                    return path.dirname(p);
                }
            }
            return undefined;
        }

        // Simulate eslint.config.js calling a getter that invokes getTSConfigRootDirFromStack
        const cfgFile = path.join(__dirname, "eslint.config.js");
        require("node:fs").writeFileSync(cfgFile, `
            module.exports = globalThis.__testGetterHolder.recommended;
        `);
        globalThis.__testGetterHolder = {
            get recommended() {
                return { rootDir: getTSConfigRootDirFromStack() };
            }
        };
        const loadedCfg = require(cfgFile);
        assert.strictEqual(loadedCfg.rootDir, __dirname);

        // Setter override, re-entrancy guard, and stackTraceLimit=0 / negative / NaN
        const errObj = { name: "CustomErr", message: "boom" };
        let reentrantReadType = null;
        const prevPrep = Error.prepareStackTrace;
        Error.prepareStackTrace = (err, sites) => {
            reentrantReadType = typeof err.stack;
            return "prepared:" + sites.length;
        };
        Error.captureStackTrace(errObj);
        assert.ok(errObj.stack.startsWith("prepared:"));
        assert.strictEqual(reentrantReadType, "string");
        errObj.stack = "overridden";
        assert.strictEqual(errObj.stack, "overridden");

        for (const lim of [0, -5, NaN]) {
            const saved = Error.stackTraceLimit;
            Error.stackTraceLimit = lim;
            const d = {};
            Error.captureStackTrace(d);
            Error.prepareStackTrace = (_, s) => s;
            assert.strictEqual(d.stack.length, 0);
            Error.stackTraceLimit = saved;
        }
        Error.prepareStackTrace = prevPrep;

        console.log("STACK_OK");
        """.write(to: dir.appendingPathComponent("stack-test.cjs"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let res = runtime.execute(
            argv: ["node", "stack-test.cjs"],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(res.exitCode == 0, "stdout: \(res.stdout)\nstderr: \(res.stderr)")
        #expect(res.stdout.contains("STACK_OK"))

        // 2. Verify ToolingAssetsLocator.minimalPolyfillFallbackJS in a fresh JSContext
        var maybeCtx1: JSContext? = JSContext()
        let fallbackCheck: String? = autoreleasepool {
            guard let ctx = maybeCtx1 else { return nil }
            var ctxErr: String?
            ctx.exceptionHandler = { _, exc in ctxErr = exc?.toString() }
            _ = ctx.evaluateScript(ToolingAssetsLocator.minimalPolyfillFallbackJS)
            #expect(ctxErr == nil, "minimalPolyfillFallbackJS error: \(String(describing: ctxErr))")
            let out = ctx.evaluateScript("""
            (function() {
                var d = {};
                var prev = Error.prepareStackTrace;
                Error.prepareStackTrace = function(_, s) { return s; };
                function caller() {
                    function outer() {
                        function inner() { Error.captureStackTrace(d, outer); }
                        inner();
                    }
                    outer();
                }
                caller();
                var captured = d.stack;
                Error.prepareStackTrace = prev;
                if (!Array.isArray(captured) || captured.length === 0) return "empty";
                var cs = captured[0];
                var methods = [
                    "getFileName", "getScriptNameOrSourceURL", "getFunctionName",
                    "getLineNumber", "getColumnNumber", "getTypeName", "getMethodName",
                    "getThis", "getFunction", "getEvalOrigin", "isToplevel", "isEval",
                    "isNative", "isConstructor", "isAsync", "isPromiseAll",
                    "getPromiseIndex", "toString"
                ];
                for (var i = 0; i < methods.length; i++) {
                    if (typeof cs[methods[i]] !== "function") return "missing:" + methods[i];
                }
                return "ok:" + cs.getFunctionName();
            })();
            """, withSourceURL: URL(fileURLWithPath: "/app/fallback-test.js"))?.toString()
            ctx.exceptionHandler = nil
            return out
        }
        JSSession.vmTeardownLock.withLock { maybeCtx1 = nil }
        #expect(fallbackCheck == "ok:caller", "fallbackCheck: \(String(describing: fallbackCheck))")

        // 3. Test JSC + V8 frame parsing (file://, @scope, TypeName.methodName, [native code], global/module/eval, V8 at new/async)
        var maybeCtx2: JSContext? = JSContext()
        var ctx2Err: String?
        let parseCheck: String = autoreleasepool {
            guard let ctx2 = maybeCtx2 else { return "" }
            ctx2.exceptionHandler = { _, exc in ctx2Err = exc?.toString() }
            _ = ctx2.evaluateScript("""
            Error.captureStackTrace = function() { throw new Error("force fallback"); };
            """)
            _ = ctx2.evaluateScript(ToolingAssetsLocator.minimalPolyfillFallbackJS)
            let out = ctx2.evaluateScript("""
            (function() {
                var synthetic = [
                    "TypeName.methodName@file:///app/node_modules/@eslint/js/index.js:12:34",
                    "@file:///app/eslint.config.js:55:41",
                    "nativeFn@[native code]",
                    "global code@/app/cli.js:3",
                    "eval code@",
                    "    at async new MyCtor (/app/src/a.ts:9:4)",
                    "    at eval at outer (/app/b.js:1:2), <anonymous>:4:5"
                ].join("\\n");
                var Saved = Error;
                globalThis.Error = function() { return { stack: synthetic }; };
                globalThis.Error.prepareStackTrace = function(_, s) { return s; };
                globalThis.Error.stackTraceLimit = 20;
                var holder = {};
                Saved.captureStackTrace(holder);
                var sites = holder.stack;
                globalThis.Error = Saved;

                return JSON.stringify({
                    count: sites.length,
                    f0: { fn: sites[0].getFunctionName(), type: sites[0].getTypeName(), meth: sites[0].getMethodName(), file: sites[0].getFileName(), line: sites[0].getLineNumber(), col: sites[0].getColumnNumber(), str: sites[0].toString() },
                    f1: { fn: sites[1].getFunctionName(), file: sites[1].getFileName(), top: sites[1].isToplevel(), line: sites[1].getLineNumber(), col: sites[1].getColumnNumber() },
                    f2: { fn: sites[2].getFunctionName(), nat: sites[2].isNative(), file: sites[2].getFileName() },
                    f3: { fn: sites[3].getFunctionName(), top: sites[3].isToplevel(), line: sites[3].getLineNumber(), col: sites[3].getColumnNumber() },
                    f4: { ev: sites[4].isEval(), org: sites[4].getEvalOrigin() },
                    f5: { fn: sites[5].getFunctionName(), asyn: sites[5].isAsync(), ctor: sites[5].isConstructor(), file: sites[5].getFileName(), line: sites[5].getLineNumber(), col: sites[5].getColumnNumber() },
                    f6: { ev: sites[6].isEval(), org: sites[6].getEvalOrigin(), line: sites[6].getLineNumber(), col: sites[6].getColumnNumber() }
                });
            })();
            """)?.toString() ?? ""
            ctx2.exceptionHandler = nil
            return out
        }
        JSSession.vmTeardownLock.withLock { maybeCtx2 = nil }
        #expect(ctx2Err == nil, "ctx2Err: \(String(describing: ctx2Err))")
        #expect(parseCheck.contains(#""count":7"#), "parseCheck: \(parseCheck)")
        #expect(parseCheck.contains(#""type":"TypeName""#), "parseCheck: \(parseCheck)")
        #expect(parseCheck.contains(#""meth":"methodName""#), "parseCheck: \(parseCheck)")
        #expect(parseCheck.contains(#""file":"file:///app/node_modules/@eslint/js/index.js""#), "parseCheck: \(parseCheck)")
        #expect(parseCheck.contains(#""file":"file:///app/eslint.config.js""#), "parseCheck: \(parseCheck)")
        #expect(parseCheck.contains(#""nat":true"#), "parseCheck: \(parseCheck)")
        #expect(parseCheck.contains(#""top":true"#), "parseCheck: \(parseCheck)")
        #expect(parseCheck.contains(#""ev":true"#), "parseCheck: \(parseCheck)")
        #expect(parseCheck.contains(#""asyn":true"#), "parseCheck: \(parseCheck)")
        #expect(parseCheck.contains(#""ctor":true"#), "parseCheck: \(parseCheck)")
        #expect(parseCheck.contains(#""file":"/app/src/a.ts""#), "parseCheck: \(parseCheck)")
    }

    @Test("node:vm builtin supports runInThisContext, createContext/runInContext/runInNewContext, Script, compileFunction, and caught SyntaxError without poisoning session.lastError")
    func nodeVMBuiltin() throws {
        let dir = try makeTempDir(prefix: "m16-vm")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Verify caught SyntaxError in vm.runInThisContext does NOT poison session.lastError
        let sandbox = SandboxPolicy(sandboxRoot: dir.path)
        let session = try #require(JSSession(
            cwd: dir.path,
            argv: ["node"],
            env: [:],
            sandbox: sandbox,
            urlSession: .shared,
            moduleCompiler: NoOpJSModuleCompiler()
        ))
        defer { session.closeAll() }

        let vmRes = session.evaluateScript("""
        (function() {
            const vm = require("node:vm");
            let caughtErr = null;
            try {
                vm.runInThisContext("const bad = {{{;", { filename: "/app/broken-vm.js" });
            } catch (e) {
                caughtErr = e.name;
            }
            let runtimeStack = "";
            try {
                vm.runInThisContext("throw new Error('vm-boom');", { filename: "/app/vm-trace.js" });
            } catch (e) {
                runtimeStack = String(e.stack || "");
            }
            return JSON.stringify({ caughtErr, hasFilenameInStack: runtimeStack.includes("vm-trace.js") });
        })();
        """)?.toString() ?? ""
        #expect(session.lastError == nil, "session.lastError was poisoned: \(String(describing: session.lastError))")
        #expect(vmRes.contains(#""caughtErr":"SyntaxError""#), "vmRes: \(vmRes)")
        #expect(vmRes.contains(#""hasFilenameInStack":true"#), "vmRes: \(vmRes)")

        // 2. Full node:vm contract test via runtime.execute
        let runtime = VibeArborJSRuntime()
        let script = """
        const assert = require("node:assert/strict");
        const vm = require("vm");

        // createContext / isContext / runInContext isolation
        const sb = { x: 10 };
        assert.strictEqual(vm.isContext(sb), false);
        const ctx = vm.createContext(sb);
        assert.strictEqual(ctx, sb);
        assert.strictEqual(vm.isContext(ctx), true);
        assert.throws(() => vm.runInContext("1 + 1", {}), TypeError);

        const out1 = vm.runInContext("x = x + 5; y = 20; this.viaThis = 99; x + y", ctx);
        assert.strictEqual(out1, 35);
        assert.strictEqual(sb.x, 15);
        assert.strictEqual(sb.y, 20);
        assert.strictEqual(sb.viaThis, 99);
        assert.strictEqual(typeof globalThis.y, "undefined");
        assert.strictEqual(typeof globalThis.viaThis, "undefined");

        // runInContext preserves options.filename in runtime error stacks
        let ctxTrace = "";
        try {
            vm.runInContext("throw new Error('ctx-boom');", ctx, { filename: "/app/vm-context-file.js" });
        } catch (e) {
            ctxTrace = String(e.stack || "");
        }
        assert.ok(ctxTrace.includes("vm-context-file.js"), "expected vm-context-file.js in stack: " + ctxTrace);

        // runInNewContext
        const sb2 = { base: 3 };
        const out2 = vm.runInNewContext("res = base * 7; res", sb2);
        assert.strictEqual(out2, 21);
        assert.strictEqual(sb2.res, 21);

        // vm.Script
        assert.throws(() => new vm.Script("function bad({{{"), SyntaxError);
        const s = new vm.Script("a + b");
        assert.strictEqual(s.runInNewContext({ a: 4, b: 8 }), 12);
        assert.ok(Buffer.isBuffer(s.createCachedData()));

        // vm.compileFunction (including parsingContext, filename in stack, and breakout rejection)
        const fn = vm.compileFunction("return a * b + factor;", ["a", "b"], {
            parsingContext: vm.createContext({ factor: 2 }),
            filename: "/app/compiled-fn.js"
        });
        assert.strictEqual(fn(3, 5), 17);

        let fnTrace = "";
        const throwingFn = vm.compileFunction("throw new Error('fn-boom');", [], {
            parsingContext: vm.createContext({}),
            filename: "/app/compiled-fn-trace.js"
        });
        try {
            throwingFn();
        } catch (e) {
            fnTrace = String(e.stack || "");
        }
        assert.ok(fnTrace.includes("compiled-fn-trace.js"), "expected compiled-fn-trace.js in stack: " + fnTrace);

        globalThis.__vaBreakoutRan = false;
        assert.throws(() => vm.compileFunction("}); globalThis.__vaBreakoutRan = true; (function(){", [], {
            parsingContext: vm.createContext({})
        }), SyntaxError);
        assert.throws(() => vm.compileFunction("return 1;", ["a){ globalThis.__vaBreakoutRan = true; } (function("], {
            parsingContext: vm.createContext({})
        }), SyntaxError);
        assert.strictEqual(globalThis.__vaBreakoutRan, false);

        console.log("VM_ALL_OK");
        """
        let execRes = runtime.execute(
            argv: ["node", "-e", script],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(execRes.exitCode == 0, "stdout: \(execRes.stdout)\nstderr: \(execRes.stderr)")
        #expect(execRes.stdout.contains("VM_ALL_OK"))
    }

    @Test("ModuleLoader & FallbackScriptTransformer handle cyclic package.json, '.', '..', CJS/ESM entry priority, TLA, and scoped identifier rewriting")
    func moduleLoaderAndFallbackTransformerHardening() throws {
        let dir = try makeTempDir(prefix: "m16-loader-hardening")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. resolvePackageDirectory infinite recursion guard ("main": "." and "exports": { ".": "." })
        let cyclicPkgDir = dir.appendingPathComponent("node_modules/cyclic-pkg", isDirectory: true)
        try FileManager.default.createDirectory(at: cyclicPkgDir, withIntermediateDirectories: true)
        try #"{"name":"cyclic-pkg","main":".","exports":{".":"."}}"#.write(
            to: cyclicPkgDir.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        try "module.exports = { cyclicOk: true };".write(
            to: cyclicPkgDir.appendingPathComponent("index.js"),
            atomically: true,
            encoding: .utf8
        )

        // 2. "." and ".." relative specifier resolution
        let subDir = dir.appendingPathComponent("rel/sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try "module.exports = { fromParent: 'parent-ok' };".write(
            to: dir.appendingPathComponent("rel/index.js"),
            atomically: true,
            encoding: .utf8
        )
        try "module.exports = { fromDot: 'dot-ok' };".write(
            to: subDir.appendingPathComponent("index.js"),
            atomically: true,
            encoding: .utf8
        )
        try "module.exports = { dot: require('.'), parent: require('..') };".write(
            to: subDir.appendingPathComponent("caller.js"),
            atomically: true,
            encoding: .utf8
        )

        // 3. CJS (`main` before `module`) vs ESM (`module` before `main`) priority
        let dualEntryDir = dir.appendingPathComponent("node_modules/dual-entry", isDirectory: true)
        try FileManager.default.createDirectory(at: dualEntryDir, withIntermediateDirectories: true)
        try #"{"name":"dual-entry","main":"./cjs.js","module":"./esm.mjs"}"#.write(
            to: dualEntryDir.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        try "module.exports = { kind: 'main-cjs' };".write(
            to: dualEntryDir.appendingPathComponent("cjs.js"),
            atomically: true,
            encoding: .utf8
        )
        try "export const kind = 'module-esm'; export default { kind };".write(
            to: dualEntryDir.appendingPathComponent("esm.mjs"),
            atomically: true,
            encoding: .utf8
        )

        // 4. CJS file with `async` + `await` inside default-param method is NOT treated as TLA
        try """
        class Helper {
          async normalize(ctx = {}) {
            return await Promise.resolve(ctx.v || 7);
          }
        }
        module.exports = new Helper();
        """.write(to: dir.appendingPathComponent("cjs-async.cjs"), atomically: true, encoding: .utf8)

        // 5. FallbackScriptTransformer.hasTopLevelAwait edge cases
        #expect(FallbackScriptTransformer.hasTopLevelAwait("async function f(opts = {}) { await x; }") == false)
        #expect(FallbackScriptTransformer.hasTopLevelAwait("async function outer(cb = async () => {}) { await x; }") == false)
        #expect(FallbackScriptTransformer.hasTopLevelAwait("async(1); { await x; }") == true)

        // 6. FallbackScriptTransformer varPattern without initializer, comments in exports/imports, and scoped rewriteImportedIdentifiers
        let tsNoInit = FallbackScriptTransformer.stripTypeScriptSyntax("let token: string;\ntoken = 'ok';")
        #expect(tsNoInit.contains("let token;"), "tsNoInit: \(tsNoInit)")

        let helperMod = dir.appendingPathComponent("helper-mod.mjs")
        try """
        export /*@__NO_SIDE_EFFECTS__*/ function makeVal(v) { return v * 2; }
        const _orig = 5;
        export {
          /* deprecated comment */
          _orig as origVal,
        };
        """.write(to: helperMod, atomically: true, encoding: .utf8)

        let esmConsumer = dir.appendingPathComponent("esm-consumer.mjs")
        try """
        import {
          /* comment in import */
          makeVal,
          origVal,
        } from "./helper-mod.mjs";
        import * as util from "./helper-mod.mjs";

        function pair(a, b) { return [a, b]; }
        const arrowCall = makeVal => pair(makeVal, makeVal);
        const arrowObj = origVal => ({ a: origVal, b: origVal });
        function destructParam({ makeVal }) { return makeVal + 1; }
        function defaultValParam(a = { makeVal }) { return a.makeVal(3); }
        // English comment ending with a period.
        const fromCommentLine = util.origVal;

        export const summary = {
          arrowCall: arrowCall(9),
          arrowObj: arrowObj(4),
          destructParam: destructParam({ makeVal: 10 }),
          defaultValParam: defaultValParam(),
          fromCommentLine,
          direct: makeVal(origVal),
        };
        """.write(to: esmConsumer, atomically: true, encoding: .utf8)

        try """
        const cyclic = require("cyclic-pkg");
        const rel = require("./rel/sub/caller.js");
        const reqDual = require("dual-entry");
        const cjsAsync = require("./cjs-async.cjs");
        const esmConsumer = require("./esm-consumer.mjs");

        Promise.all([import("dual-entry"), cjsAsync.normalize({ v: 11 })]).then(([impDual, normVal]) => {
          console.log(JSON.stringify({
            cyclicOk: cyclic.cyclicOk,
            dot: rel.dot.fromDot,
            parent: rel.parent.fromParent,
            reqDual: reqDual.kind,
            impDual: impDual.kind,
            normVal,
            summary: esmConsumer.summary,
          }));
        });
        """.write(to: dir.appendingPathComponent("verify-loader.cjs"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let res = runtime.execute(
            argv: ["node", "verify-loader.cjs"],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(res.exitCode == 0, "stdout: \(res.stdout)\nstderr: \(res.stderr)")
        #expect(res.stdout.contains(#""cyclicOk":true"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""dot":"dot-ok""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""parent":"parent-ok""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""reqDual":"main-cjs""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""impDual":"module-esm""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""normVal":11"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""arrowCall":[9,9]"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""arrowObj":{"a":4,"b":4}"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""destructParam":11"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""defaultValParam":6"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""fromCommentLine":5"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""direct":10"#), "stdout: \(res.stdout)")
    }

    @Test("URLSearchParams iterables/non-enumerable, Response(ReadableStream) + highWaterMark 0 + clone tee, fs.mkdtemp, import.meta.*, asset queries, and CJS main-first")
    func webStreamsSearchParamsMkdtempMetaAssetsAndCjsMainFirst() async throws {
        let dir = try makeTempDir(prefix: "m16-compat-parity")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Dual-entry `esquery`-style package with BOTH `main` (CJS) and `module` (ESM)
        let pkgDir = dir.appendingPathComponent("node_modules/esquery-like", isDirectory: true)
        try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)
        try #"{"name":"esquery-like","version":"1.0.0","main":"./dist/cjs.js","module":"./dist/esm.mjs"}"#.write(
            to: pkgDir.appendingPathComponent("package.json"),
            atomically: true,
            encoding: .utf8
        )
        let distDir = pkgDir.appendingPathComponent("dist", isDirectory: true)
        try FileManager.default.createDirectory(at: distDir, withIntermediateDirectories: true)
        try "module.exports = { parse: () => 'cjs-parse' };\n".write(
            to: distDir.appendingPathComponent("cjs.js"),
            atomically: true,
            encoding: .utf8
        )
        try "export default function parse() { return 'esm-default'; }\n".write(
            to: distDir.appendingPathComponent("esm.mjs"),
            atomically: true,
            encoding: .utf8
        )

        // 2. Asset files for ?url / ?raw / ?inline
        let assetsDir = dir.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        try "hello-raw-asset".write(to: assetsDir.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
        try "<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>".write(
            to: assetsDir.appendingPathComponent("icon.svg"),
            atomically: true,
            encoding: .utf8
        )

        let entryFile = dir.appendingPathComponent("entry.mjs")
        try #"""
        import rawNote from "./assets/note.txt?raw";
        import urlIcon from "./assets/icon.svg?url";
        import inlineIcon from "./assets/icon.svg?inline";
        import { createRequire } from "node:module";
        import fs from "node:fs";
        import os from "node:os";

        const req = createRequire(import.meta.url);
        const esq = req("esquery-like");

        // URLSearchParams
        const usp1 = new URLSearchParams("b=2&a=1&a=3");
        const uspCopy = new URLSearchParams(usp1);
        const uspMap = new URLSearchParams(new Map([["x", "10"], ["y", "20"]]).entries());
        const uspKeys = Object.keys(usp1);
        uspCopy.delete("a", "1");
        const hasA3 = uspCopy.has("a", "3");
        const hasA1 = uspCopy.has("a", "1");
        usp1.sort();

        // ReadableStream highWaterMark: 0 pull count === 2
        let pulls = 0;
        let canceledReason = null;
        const hwm0Stream = new ReadableStream({
          pull(controller) {
            pulls++;
            if (pulls === 1) controller.enqueue(new Uint8Array([65, 66]));
            else controller.close();
          },
          cancel(reason) {
            canceledReason = reason;
          }
        }, { highWaterMark: 0 });
        const reader = hwm0Stream.getReader();
        const r1 = await reader.read();
        const r2 = await reader.read();

        const cancelable = new ReadableStream({
          cancel(reason) { canceledReason = reason; }
        });
        await cancelable.cancel("stop-now");

        // Response(ReadableStream) + clone() tee
        const textStream = new ReadableStream({
          start(c) {
            c.enqueue(new TextEncoder().encode("hello "));
            c.enqueue("stream");
            c.close();
          }
        });
        const resp = new Response(textStream, { status: 201 });
        const cloned = resp.clone();
        const bodyText1 = await resp.text();
        const bodyText2 = await cloned.text();

        // fs.mkdtempSync & fs.promises.mkdtemp
        const tmpBase = os.tmpdir() + "/va-mkdtemp-";
        const mkSync = fs.mkdtempSync(tmpBase);
        const mkSyncBuf = fs.mkdtempSync(tmpBase, "buffer");
        const mkAsync = await fs.promises.mkdtemp(tmpBase);

        console.log(JSON.stringify({
          cjsParse: esq.parse(),
          rawNote,
          urlIcon,
          inlineStartsSvg: inlineIcon.startsWith("data:image/svg+xml;base64,"),
          metaDirname: import.meta.dirname,
          metaDir: import.meta.dir,
          metaFilename: import.meta.filename,
          metaUrl: import.meta.url,
          metaResolve: typeof import.meta.resolve === "function" ? import.meta.resolve("./assets/note.txt") : null,
          uspKeysLen: uspKeys.length,
          uspSize: usp1.size,
          uspSorted: usp1.toString(),
          uspMapStr: uspMap.toString(),
          hasA3,
          hasA1,
          pulls,
          r1Val: Array.from(r1.value),
          r2Done: r2.done,
          canceledReason,
          bodyText1,
          bodyText2,
          mkSyncExists: fs.existsSync(mkSync),
          mkSyncBufIsBuffer: Buffer.isBuffer(mkSyncBuf),
          mkAsyncExists: fs.existsSync(mkAsync),
        }));
        """#.write(to: entryFile, atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let res = await runtime.executeAsync(
            argv: ["bun", "entry.mjs"],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(res.exitCode == 0, "stdout: \(res.stdout)\nstderr: \(res.stderr)")
        #expect(res.stdout.contains(#""cjsParse":"cjs-parse""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""rawNote":"hello-raw-asset""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""urlIcon":"/assets/icon.svg""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""inlineStartsSvg":true"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""uspKeysLen":0"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""uspSize":3"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""uspSorted":"a=1&a=3&b=2""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""uspMapStr":"x=10&y=20""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""hasA3":true"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""hasA1":false"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""pulls":2"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""r1Val":[65,66]"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""r2Done":true"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""canceledReason":"stop-now""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""bodyText1":"hello stream""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""bodyText2":"hello stream""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""mkSyncExists":true"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""mkSyncBufIsBuffer":true"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""mkAsyncExists":true"#), "stdout: \(res.stdout)")
    }

    @Test("Configurable Web globals, reactive URL setters, and __esModule without default (__toESM)")
    func testStep4WebGlobalsReactiveURLAndTslibToESM() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeArborStep4Web-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try #"""
        exports.__esModule = true;
        exports.__assign = function(t, s) { return Object.assign(t, s); };
        """#.write(to: dir.appendingPathComponent("tslib-like.cjs"), atomically: true, encoding: .utf8)

        try #"""
        import tslibDefault, { __assign } from "./tslib-like.cjs";

        const fetchDesc = Object.getOwnPropertyDescriptor(globalThis, "fetch");
        const urlDesc = Object.getOwnPropertyDescriptor(globalThis, "URL");

        const u = new URL("https://user:pass@example.com:8080/a/b?foo=1#p3");
        u.hash = "";
        const afterClearHash = u.href;

        u.search = "?x=1&y=2";
        const afterSetSearch = u.href;
        const paramX = u.searchParams.get("x");

        u.searchParams.set("z", "3");
        const afterParamMut = u.href;

        u.pathname = "/api/v2";
        u.port = "9090";
        const afterPathPort = u.href;
        const originVal = u.origin;

        u.href = "http://other.test:3000/hello?k=v#end";
        const afterHrefSet = {
          href: u.href,
          host: u.host,
          pathname: u.pathname,
          search: u.search,
          hash: u.hash,
          k: u.searchParams.get("k"),
        };

        // Verify configurable Web global can be redefined cleanly
        const origFetch = globalThis.fetch;
        Object.defineProperty(globalThis, "fetch", { value: () => "stubbed", configurable: true, writable: true });
        const stubbedFetchResult = globalThis.fetch();
        Object.defineProperty(globalThis, "fetch", fetchDesc);

        const assigned = __assign({ a: 1 }, { b: 2 });
        const defaultAssigned = tslibDefault.__assign({ c: 3 }, { d: 4 });

        console.log(JSON.stringify({
          fetchConfigurable: Boolean(fetchDesc && fetchDesc.configurable),
          urlConfigurable: Boolean(urlDesc && urlDesc.configurable),
          afterClearHash,
          afterSetSearch,
          paramX,
          afterParamMut,
          afterPathPort,
          originVal,
          afterHrefSet,
          stubbedFetchResult,
          fetchRestored: globalThis.fetch === origFetch,
          assigned,
          defaultAssigned,
        }));
        """#.write(to: dir.appendingPathComponent("entry.mjs"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let res = await runtime.executeAsync(
            argv: ["bun", "entry.mjs"],
            cwd: dir.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": dir.path]
        )
        #expect(res.exitCode == 0, "stdout: \(res.stdout)\nstderr: \(res.stderr)")
        #expect(res.stdout.contains(#""fetchConfigurable":true"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""urlConfigurable":true"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""afterClearHash":"https://user:pass@example.com:8080/a/b?foo=1""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""afterSetSearch":"https://user:pass@example.com:8080/a/b?x=1&y=2""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""paramX":"1""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""afterParamMut":"https://user:pass@example.com:8080/a/b?x=1&y=2&z=3""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""afterPathPort":"https://user:pass@example.com:9090/api/v2?x=1&y=2&z=3""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""originVal":"https://example.com:9090""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""k":"v""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""stubbedFetchResult":"stubbed""#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""fetchRestored":true"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""assigned":{"a":1,"b":2}"#), "stdout: \(res.stdout)")
        #expect(res.stdout.contains(#""defaultAssigned":{"c":3,"d":4}"#), "stdout: \(res.stdout)")
    }
}
