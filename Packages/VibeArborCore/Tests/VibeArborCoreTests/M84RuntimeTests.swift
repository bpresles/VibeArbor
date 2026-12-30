import Foundation
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("M8.4 TypeScriptCheckerRunner, Bun.serve E2E & Unsupported Tool Scope", .serialized, .jsRuntimeGate)
struct M84RuntimeTests {

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - TypeScriptCheckerRunner

    @Test("TypeScriptCheckerRunner enforces 700 MiB memory guard with actionable bun check warning")
    func tscMemoryGuardRefusesBelow700MiB() throws {
        let root = try makeTempDirectory(prefix: "m84-tsc-mem")
        defer { try? FileManager.default.removeItem(at: root) }

        let tsLibDir = root.appendingPathComponent("node_modules/typescript/lib", isDirectory: true)
        try FileManager.default.createDirectory(at: tsLibDir, withIntermediateDirectories: true)
        try "throw new Error('should not execute below 700 MiB');\n".write(
            to: tsLibDir.appendingPathComponent("typescript.js"),
            atomically: true,
            encoding: .utf8
        )

        let sandbox = SandboxPolicy(sandboxRoot: root.path)
        let lowMemBytes: UInt64 = 512 * 1024 * 1024 // 512 MiB < 700 MiB
        let res = TypeScriptCheckerRunner.run(
            args: ["-b", "--noEmit"],
            cwd: root.path,
            sandbox: sandbox,
            availableMemoryBytes: lowMemBytes
        )

        #expect(res.exitCode == 1)
        #expect(res.stderr.contains("700 MiB"))
        #expect(res.stderr.contains("bun check"))
    }

    @Test("TypeScriptCheckerRunner runs project typescript.js in disposable JSContext for tsc -b --noEmit & tsc -p --noEmit")
    func tscRunsProjectTypeScriptJSInDisposableContext() throws {
        let root = try makeTempDirectory(prefix: "m84-tsc-exec")
        defer { try? FileManager.default.removeItem(at: root) }

        let tsLibDir = root.appendingPathComponent("node_modules/typescript/lib", isDirectory: true)
        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: tsLibDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)

        try #"{ "compilerOptions": { "strict": true, "noEmit": true } }"#.write(
            to: root.appendingPathComponent("tsconfig.json"),
            atomically: true,
            encoding: .utf8
        )
        try #"{ "compilerOptions": { "strict": true, "noEmit": true } }"#.write(
            to: root.appendingPathComponent("tsconfig.app.json"),
            atomically: true,
            encoding: .utf8
        )
        try "export const ok: number = 42;\n".write(
            to: srcDir.appendingPathComponent("index.ts"),
            atomically: true,
            encoding: .utf8
        )

        // Realistic UMD/CJS mock of typescript.js exercising require('fs'/'path'/'os'/'crypto'), process, ts.sys, and executeCommandLine
        let mockTypeScriptJS = """
        const fs = require("fs");
        const path = require("path");
        const os = require("os");
        const crypto = require("crypto");

        const sys = {
            args: process.argv.slice(2),
            newLine: os.EOL,
            write: (s) => process.stdout.write(s),
            readFile: (p) => fs.existsSync(p) ? fs.readFileSync(p, "utf8") : undefined,
            fileExists: (p) => fs.existsSync(p),
            directoryExists: (p) => {
                const st = fs.statSync(p, { throwIfNoEntry: false });
                return Boolean(st && st.isDirectory());
            },
            getCurrentDirectory: () => process.cwd(),
            getModifiedTime: (p) => {
                const st = fs.statSync(p, { throwIfNoEntry: false });
                return st ? st.mtime : undefined;
            },
            setModifiedTime: (p, time) => fs.utimesSync(p, time, time),
            createSHA256Hash: (s) => crypto.createHash("sha256").update(s).digest("hex"),
            exit: (code) => process.exit(code)
        };

        module.exports = {
            version: "5.8.3-mock",
            sys,
            executeCommandLine(system, cb, args) {
                const cwd = system.getCurrentDirectory();
                let tsconfig = path.join(cwd, "tsconfig.json");
                const pIdx = args.indexOf("-p");
                if (pIdx >= 0 && args[pIdx + 1]) {
                    tsconfig = path.resolve(cwd, args[pIdx + 1]);
                }
                if (!system.fileExists(tsconfig)) {
                    system.write("error TS5058: The specified path does not exist: '" + tsconfig + "'." + system.newLine);
                    system.exit(1);
                    return;
                }
                const targetFile = path.join(cwd, "src", "index.ts");
                const rawBuf = system.readFile(targetFile);
                const rawBytes = fs.readFileSync(targetFile);
                if (!Buffer.isBuffer(rawBytes) || rawBytes.length === 0 || typeof rawBytes[0] !== "number" || !rawBytes.toString("utf8").includes("export")) {
                    system.write("error: fs.readFileSync without encoding did not return byte-indexed Buffer" + system.newLine);
                    system.exit(1);
                    return;
                }
                const text = rawBuf || "";
                const hash = system.createSHA256Hash(text);
                if (text.includes("TYPE_ERROR_MARKER")) {
                    system.write("src/index.ts(1,7): error TS2322: Type 'string' is not assignable to type 'number'." + system.newLine);
                    system.exit(2);
                    return;
                }
                const mode = args.includes("-b") ? "build" : "project";
                system.write("tsc-ok:" + mode + ":" + path.basename(tsconfig) + ":" + hash.slice(0, 8) + system.newLine);
                system.exit(0);
            }
        };
        """
        try mockTypeScriptJS.write(
            to: tsLibDir.appendingPathComponent("typescript.js"),
            atomically: true,
            encoding: .utf8
        )

        // Verify upward discovery from nested src/ subdirectory
        let sandbox = SandboxPolicy(sandboxRoot: root.path)
        let foundFromSrc = TypeScriptCheckerRunner.findTypeScriptLibrary(from: srcDir.path, sandbox: sandbox)
        #expect(foundFromSrc?.hasSuffix("node_modules/typescript/lib/typescript.js") == true)

        // Test via VibeArborJSRuntime.runTsc (`tsc -b --noEmit` & `tsc -p tsconfig.app.json --noEmit`)
        let mockCompiler = RecordingOXCCompiler()
        let runtime = VibeArborJSRuntime(moduleCompiler: mockCompiler)
        let buildRes = runtime.execute(
            argv: ["bun", "tsc", "-b", "--noEmit"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(buildRes.exitCode == 0, "stderr: \(buildRes.stderr)")
        #expect(buildRes.stdout.contains("tsc-ok:build:tsconfig.json:"))

        let projectRes = runtime.execute(
            argv: ["tsc", "-p", "tsconfig.app.json", "--noEmit"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(projectRes.exitCode == 0, "stderr: \(projectRes.stderr)")
        #expect(projectRes.stdout.contains("tsc-ok:project:tsconfig.app.json:"))

        // Induce type error and confirm TS diagnostic surfaces with non-zero exitCode
        try "export const broken: number = 'oops'; // TYPE_ERROR_MARKER\n".write(
            to: srcDir.appendingPathComponent("index.ts"),
            atomically: true,
            encoding: .utf8
        )
        let errRes = runtime.execute(
            argv: ["tsc", "-p", "tsconfig.json", "--noEmit"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(errRes.exitCode == 2)
        #expect(errRes.stderr.contains("error TS2322"))

        // Confirm `bun check` still uses instant OXC compiler directly
        let checkRes = runtime.execute(
            argv: ["bun", "check", "src/index.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(checkRes.exitCode == 0)
        #expect(checkRes.stdout.contains("check ok: src/index.ts"))
        #expect(mockCompiler.recordedModes.contains(.check))

        // Reject --watch mode and sandbox-escaping cwd
        let watchRes = TypeScriptCheckerRunner.run(
            args: ["--watch", "--noEmit"],
            cwd: root.path,
            sandbox: sandbox,
            availableMemoryBytes: nil
        )
        #expect(watchRes.exitCode == 1)
        #expect(watchRes.stderr.contains("--watch"))

        let outsideEscapeRes = TypeScriptCheckerRunner.run(
            args: ["--noEmit"],
            cwd: root.deletingLastPathComponent().path,
            sandbox: sandbox,
            availableMemoryBytes: nil
        )
        #expect(outsideEscapeRes.exitCode == 1)
        #expect(outsideEscapeRes.stderr.contains("escapes sandbox root"))
    }

    // MARK: - Bun.serve End-to-End Mock Hook Roundtrip

    @Test("Bun.serve keeps JSSession alive, dispatches GET/POST Request -> Response via hook, supports reload and stop")
    func bunServeRegistrationAndRequestResponseRoundtrip() async throws {
        let root = try makeTempDirectory(prefix: "m84-bun-serve")
        defer { try? FileManager.default.removeItem(at: root) }

        let hookBox = MockServeCoordinatorBox()

        let runtime = VibeArborJSRuntime(
            onServeRequest: { registration in
                hookBox.register(registration, assignedPort: 48888)
                return nil
            },
            onServeStop: { serverID in
                hookBox.markStopped(serverID: serverID)
            }
        )

        let serverScript = """
        const server = Bun.serve({
            port: 0,
            hostname: "127.0.0.1",
            async fetch(req) {
                const url = new URL(req.url);
                if (url.pathname === "/hello") {
                    return Response.json(
                        { hello: url.searchParams.get("name") || "world", port: server.port },
                        { status: 200, headers: { "X-Serve-Mode": "bun_serve" } }
                    );
                }
                if (req.method === "POST" && url.pathname === "/echo") {
                    const body = await req.json();
                    return new Response(JSON.stringify({ received: body, hdr: req.headers.get("x-custom") }), {
                        status: 201,
                        headers: { "Content-Type": "application/json", "X-Echo": "1" }
                    });
                }
                if (url.pathname === "/throw") {
                    throw new Error("sync-boom");
                }
                if (url.pathname === "/reject") {
                    return Promise.reject(new Error("async-boom"));
                }
                if (url.pathname === "/reload-now") {
                    server.reload({
                        fetch(nextReq) {
                            const nextUrl = new URL(nextReq.url);
                            if (nextUrl.pathname === "/shutdown") {
                                setTimeout(() => server.stop(), 5);
                                return new Response("bye-reloaded", { status: 200 });
                            }
                            return Response.json({ reloaded: true, path: nextUrl.pathname }, { status: 200 });
                        }
                    });
                    return Response.json({ switched: true });
                }
                if (url.pathname === "/shutdown") {
                    setTimeout(() => server.stop(), 5);
                    return new Response("bye", { status: 200 });
                }
                return new Response("not-found", { status: 404 });
            }
        });
        console.log("LISTENING:" + server.port + ":" + server.url.origin);
        """

        let serverTask = Task {
            await runtime.executeAsync(
                argv: ["bun", "eval", serverScript],
                cwd: root.path,
                env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
            )
        }

        let reg = try await hookBox.waitForRegistration(timeoutSeconds: 3.0)
        #expect(reg.port == 0)
        #expect(reg.hostname == "127.0.0.1")

        // 1. GET /hello?name=vibe
        let getResp = reg.dispatchRequest(
            BunServeRequestPayload(
                method: "GET",
                path: "/hello",
                query: "name=vibe",
                headers: ["host": "127.0.0.1:48888"]
            )
        )
        let getUnwrapped = try #require(getResp)
        #expect(getUnwrapped.status == 200)
        #expect(getUnwrapped.headers.first(where: { $0.key.lowercased() == "x-serve-mode" })?.value == "bun_serve")
        let getJSON = try JSONSerialization.jsonObject(with: getUnwrapped.body) as? [String: Any]
        #expect(getJSON?["hello"] as? String == "vibe")
        #expect(getJSON?["port"] as? Int == 48888)

        // 2. POST /echo with JSON body & custom header
        let postResp = reg.dispatchRequest(
            BunServeRequestPayload(
                method: "POST",
                path: "/echo",
                headers: [
                    "host": "127.0.0.1:48888",
                    "content-type": "application/json",
                    "x-custom": "m84-token",
                ],
                body: Data(#"{"count":7}"#.utf8)
            )
        )
        let postUnwrapped = try #require(postResp)
        #expect(postUnwrapped.status == 201)
        #expect(postUnwrapped.headers.first(where: { $0.key.lowercased() == "x-echo" })?.value == "1")
        let postJSON = try JSONSerialization.jsonObject(with: postUnwrapped.body) as? [String: Any]
        #expect((postJSON?["received"] as? [String: Any])?["count"] as? Int == 7)
        #expect(postJSON?["hdr"] as? String == "m84-token")

        // 3. Throwing and rejecting handlers return HTTP 500 JSON without killing the server
        let throwResp = try #require(reg.dispatchRequest(
            BunServeRequestPayload(method: "GET", path: "/throw", headers: ["host": "127.0.0.1:48888"])
        ))
        #expect(throwResp.status == 500)
        #expect(String(data: throwResp.body, encoding: .utf8)?.contains("sync-boom") == true)

        let rejectResp = try #require(reg.dispatchRequest(
            BunServeRequestPayload(method: "GET", path: "/reject", headers: ["host": "127.0.0.1:48888"])
        ))
        #expect(rejectResp.status == 500)
        #expect(String(data: rejectResp.body, encoding: .utf8)?.contains("async-boom") == true)

        // 4. server.reload({ fetch }) swaps active handler live
        let switchResp = try #require(reg.dispatchRequest(
            BunServeRequestPayload(method: "GET", path: "/reload-now", headers: ["host": "127.0.0.1:48888"])
        ))
        #expect(switchResp.status == 200)

        let reloadedResp = try #require(reg.dispatchRequest(
            BunServeRequestPayload(method: "GET", path: "/after-reload", headers: ["host": "127.0.0.1:48888"])
        ))
        #expect(reloadedResp.status == 200)
        let reloadedJSON = try JSONSerialization.jsonObject(with: reloadedResp.body) as? [String: Any]
        #expect(reloadedJSON?["reloaded"] as? Bool == true)
        #expect(reloadedJSON?["path"] as? String == "/after-reload")

        // 5. Shutdown via JS server.stop() tears down cleanly
        let shutdownResp = reg.dispatchRequest(
            BunServeRequestPayload(method: "GET", path: "/shutdown", headers: ["host": "127.0.0.1:48888"])
        )
        #expect(shutdownResp?.status == 200)
        #expect(String(data: shutdownResp?.body ?? Data(), encoding: .utf8) == "bye-reloaded")

        let execResult = await serverTask.value
        #expect(execResult.exitCode == 0, "stderr: \(execResult.stderr)")
        #expect(execResult.stdout.contains("LISTENING:48888:http://127.0.0.1:48888"))
        #expect(hookBox.stoppedServerIDs.contains(reg.serverID))

        // 6. External stopSession() tears down a Bun.serve session that never calls server.stop()
        let hookBox2 = MockServeCoordinatorBox()
        let runtime2 = VibeArborJSRuntime(
            onServeRequest: { registration in
                hookBox2.register(registration, assignedPort: 48889)
                return nil
            },
            onServeStop: { serverID in
                hookBox2.markStopped(serverID: serverID)
            }
        )
        let task2 = Task {
            await runtime2.executeAsync(
                argv: ["bun", "eval", "Bun.serve({ port: 48889, fetch() { return new Response('alive'); } });"],
                cwd: root.path,
                env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
            )
        }
        let reg2 = try await hookBox2.waitForRegistration(timeoutSeconds: 3.0)
        let aliveResp = reg2.dispatchRequest(BunServeRequestPayload(method: "GET", path: "/"))
        #expect(aliveResp?.status == 200)
        reg2.stopSession()
        let res2 = await task2.value
        #expect(res2.exitCode == 0, "stderr: \(res2.stderr)")
        // Calling dispatchRequest after session close returns nil immediately (no 30s hang)
        #expect(reg2.dispatchRequest(BunServeRequestPayload(method: "GET", path: "/")) == nil)

        // 7. JSSession.closeAll() without server.stop() (e.g. task cancellation) fires onServeStop so no HTTP server is orphaned
        let hookBox3 = MockServeCoordinatorBox()
        let runtime3 = VibeArborJSRuntime(
            onServeRequest: { registration in
                hookBox3.register(registration, assignedPort: 48890)
                return nil
            },
            onServeStop: { serverID in
                hookBox3.markStopped(serverID: serverID)
            }
        )
        let task3 = Task {
            await runtime3.executeAsync(
                argv: ["bun", "eval", "Bun.serve({ port: 48890, fetch() { return new Response('orphan-check'); } });"],
                cwd: root.path,
                env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
            )
        }
        let reg3 = try await hookBox3.waitForRegistration(timeoutSeconds: 3.0)
        task3.cancel()
        let res3 = await task3.value
        #expect(res3.exitCode == 130)
        #expect(hookBox3.stoppedServerIDs.contains(reg3.serverID))
    }

    // MARK: - videogenerator/web/server.ts Scope Verification

    @Test("Invoking remotion, ffmpeg, playwright, or docker from script or CLI returns clear actionable error")
    func unsupportedDesktopToolsScopeErrors() throws {
        let root = try makeTempDirectory(prefix: "m84-scope")
        defer { try? FileManager.default.removeItem(at: root) }

        let runtime = VibeArborJSRuntime()

        for tool in ["remotion", "ffmpeg", "playwright", "docker"] {
            let cliRes = runtime.execute(
                argv: ["bun", tool],
                cwd: root.path,
                env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
            )
            #expect(cliRes.exitCode == 1)
            #expect(cliRes.stderr.contains(tool))
            #expect(cliRes.stderr.contains("outside the iPadOS sandbox runtime scope"))

            let spawnRes = runtime.execute(
                argv: ["bun", "eval", "Bun.spawn([\"\(tool)\", \"--version\"]);"],
                cwd: root.path,
                env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
            )
            #expect(spawnRes.exitCode == 1)
            #expect(spawnRes.stderr.contains(tool))
            #expect(spawnRes.stderr.contains("outside the iPadOS sandbox runtime scope"))
        }

        let cpRes = runtime.execute(
            argv: ["bun", "eval", "const { execSync } = require('node:child_process'); execSync('ffmpeg -version');"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(cpRes.exitCode == 1)
        #expect(cpRes.stderr.contains("ffmpeg"))
        #expect(cpRes.stderr.contains("outside the iPadOS sandbox runtime scope"))

        let importRes = runtime.execute(
            argv: ["bun", "eval", "require('@remotion/renderer');"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(importRes.exitCode == 1)
        #expect(importRes.stderr.contains("@remotion/renderer"))
        #expect(importRes.stderr.contains("outside the iPadOS sandbox runtime scope"))
    }

    // MARK: - Virtual FD APIs & Bundler Shim Declarations

    @Test("TypeScriptCheckerRunner supports virtual FD fs.openSync/writeSync/readSync/fstatSync/fsyncSync/closeSync and error codes")
    func tscVirtualFileDescriptorsAndGuards() throws {
        let root = try makeTempDirectory(prefix: "m84-tsc-fd")
        defer { try? FileManager.default.removeItem(at: root) }

        let tsLibDir = root.appendingPathComponent("node_modules/typescript/lib", isDirectory: true)
        try FileManager.default.createDirectory(at: tsLibDir, withIntermediateDirectories: true)

        let tsbuildinfoPath = root.appendingPathComponent("node_modules/.tmp/tsconfig.app.tsbuildinfo").path
        let gitPath = root.appendingPathComponent(".git/config").path

        let mockTS = """
        const fs = require("node:fs");
        module.exports = {
            sys: {},
            executeCommandLine: function(sys, cb, args) {
                const target = \(Self.jsStringLiteral(tsbuildinfoPath));
                const payload = '{"program":{"fileNames":["héllo 🚀"]}}';
                const wfd = fs.openSync(target, "w");
                const written = fs.writeSync(wfd, payload, undefined, "utf8");
                fs.fsyncSync(wfd);
                const wst = fs.fstatSync(wfd);
                fs.closeSync(wfd);

                let ebadfCode = "";
                try { fs.writeSync(wfd, "nope", undefined, "utf8"); } catch (e) { ebadfCode = e.code || ""; }

                let eexistCode = "";
                try { fs.openSync(target, "wx"); } catch (e) { eexistCode = e.code || ""; }

                let eexistNumCode = "";
                try { fs.openSync(target, fs.constants.O_CREAT | fs.constants.O_EXCL | fs.constants.O_WRONLY); } catch (e) { eexistNumCode = e.code || ""; }

                let enoentCode = "";
                try { fs.openSync(target + ".missing", "r"); } catch (e) { enoentCode = e.code || ""; }

                // Buffer writeSync overload + numeric flags + unpadded base64 roundtrip + Buffer helpers
                const binPath = target + ".bin";
                const unpaddedB64 = Buffer.from("SGVsbG8", "base64").toString("utf8");
                const b1 = Buffer.from("XXhello", "utf8");
                const b2 = Buffer.from(" world", "utf8");
                const concatText = Buffer.concat([b1.subarray(2), b2]).toString("utf8");
                const abByteLen = Buffer.byteLength(new ArrayBuffer(7));
                const copyDst = Buffer.alloc(5);
                b1.copy(copyDst, 0, 2, 7);
                const bfd = fs.openSync(binPath, fs.constants.O_CREAT | fs.constants.O_RDWR | fs.constants.O_APPEND);
                fs.writeSync(bfd, b1, 2, 5, 0);
                fs.writeSync(bfd, b2, 0, b2.length, undefined);
                const bReadBuf = Buffer.alloc(16);
                const bReadN = fs.readSync(bfd, bReadBuf, 0, 16, 0);
                fs.closeSync(bfd);

                // rmdirSync / rmSync / renameSync / copyFileSync semantics
                const tmpDir = target + ".dir";
                const subFile = tmpDir + "/a.txt";
                const copiedFile = tmpDir + "/b.txt";
                const renamedFile = tmpDir + "/c.txt";
                fs.mkdirSync(tmpDir, { recursive: true });
                fs.writeFileSync(subFile, "ok");
                fs.copyFileSync(subFile, copiedFile);
                fs.renameSync(copiedFile, renamedFile);
                let rmdirFileCode = "";
                try { fs.rmdirSync(subFile); } catch (e) { rmdirFileCode = e.code || ""; }
                let rmdirNonEmptyCode = "";
                try { fs.rmdirSync(tmpDir); } catch (e) { rmdirNonEmptyCode = e.code || ""; }
                fs.rmSync(subFile);
                fs.unlinkSync(renamedFile);
                fs.rmdirSync(tmpDir);

                const rfd = fs.openSync(target, fs.constants.O_RDONLY);
                const buf = Buffer.alloc(64);
                const n = fs.readSync(rfd, buf, 0, 64, -5);
                const readBack = buf.subarray(0, n).toString("utf8");
                fs.closeSync(rfd);

                // .git & sandbox root protections
                let gitCode = "";
                try { fs.openSync(\(Self.jsStringLiteral(gitPath)), "w"); } catch (e) { gitCode = e.code || ""; }
                let gitUnlinkCode = "";
                try { fs.unlinkSync(\(Self.jsStringLiteral(gitPath))); } catch (e) { gitUnlinkCode = e.code || ""; }
                let gitMkdirCode = "";
                try { fs.mkdirSync(\(Self.jsStringLiteral(root.appendingPathComponent(".git/sub").path)), { recursive: true }); } catch (e) { gitMkdirCode = e.code || ""; }
                let rootRmCode = "";
                try { fs.rmSync(\(Self.jsStringLiteral(root.path)), { recursive: true }); } catch (e) { rootRmCode = e.code || ""; }
                let gitParentRmCode = "";
                try { fs.rmSync(\(Self.jsStringLiteral(root.appendingPathComponent("repo").path)), { recursive: true }); } catch (e) { gitParentRmCode = e.code || ""; }

                process.stdout.write(JSON.stringify({
                    written: written,
                    statSize: wst.size,
                    readBack: readBack,
                    unpaddedB64: unpaddedB64,
                    concatText: concatText,
                    abByteLen: abByteLen,
                    copiedHello: copyDst.toString("utf8"),
                    binReadBack: bReadBuf.subarray(0, bReadN).toString("utf8"),
                    ebadfCode: ebadfCode,
                    eexistCode: eexistCode,
                    eexistNumCode: eexistNumCode,
                    enoentCode: enoentCode,
                    rmdirFileCode: rmdirFileCode,
                    rmdirNonEmptyCode: rmdirNonEmptyCode,
                    gitCode: gitCode,
                    gitUnlinkCode: gitUnlinkCode,
                    gitMkdirCode: gitMkdirCode,
                    rootRmCode: rootRmCode,
                    gitParentRmCode: gitParentRmCode
                }));
                sys.exit(0);
            }
        };
        """
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("repo/.git", isDirectory: true),
            withIntermediateDirectories: true
        )
        try mockTS.write(to: tsLibDir.appendingPathComponent("typescript.js"), atomically: true, encoding: .utf8)

        let sandbox = SandboxPolicy(sandboxRoot: root.path)
        let res = TypeScriptCheckerRunner.run(
            args: ["-b", "--noEmit"],
            cwd: root.path,
            sandbox: sandbox,
            availableMemoryBytes: nil
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")

        let savedContent = try String(contentsOfFile: tsbuildinfoPath, encoding: .utf8)
        let expectedPayload = "{\"program\":{\"fileNames\":[\"héllo 🚀\"]}}"
        #expect(savedContent == expectedPayload)

        let data = try #require(res.stdout.data(using: .utf8))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["written"] as? Int == expectedPayload.utf8.count)
        #expect(json["statSize"] as? Int == expectedPayload.utf8.count)
        #expect(json["readBack"] as? String == expectedPayload)
        #expect(json["unpaddedB64"] as? String == "Hello")
        #expect(json["concatText"] as? String == "hello world")
        #expect(json["abByteLen"] as? Int == 7)
        #expect(json["copiedHello"] as? String == "hello")
        #expect(json["binReadBack"] as? String == "hello world")
        #expect(json["ebadfCode"] as? String == "EBADF")
        #expect(json["eexistCode"] as? String == "EEXIST")
        #expect(json["eexistNumCode"] as? String == "EEXIST")
        #expect(json["enoentCode"] as? String == "ENOENT")
        #expect(json["rmdirFileCode"] as? String == "ENOTDIR")
        #expect(json["rmdirNonEmptyCode"] as? String == "ENOTEMPTY")
        #expect(json["gitCode"] as? String == "EACCES")
        #expect(json["gitUnlinkCode"] as? String == "EACCES")
        #expect(json["gitMkdirCode"] as? String == "EACCES")
        #expect(json["rootRmCode"] as? String == "EACCES")
        #expect(json["gitParentRmCode"] as? String == "EACCES")
    }

    @Test("BunShimResolver generates .d.ts artifacts and TypeScriptCheckerRunner auto-upgrades legacy stubs only")
    func bundlerShimDeclarationsAndAutoUpgrade() throws {
        let root = try makeTempDirectory(prefix: "m84-shim-dts")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        for pkg in ["rolldown", "rollup", "esbuild", "lightningcss"] {
            let dest = root.appendingPathComponent("generated/\(pkg)", isDirectory: true)
            try BunShimResolver.writeShimPackageFiles(
                installName: pkg,
                version: "0.0.0-shim",
                shimTarget: nil,
                destURL: dest
            )
            let pkgData = try Data(contentsOf: dest.appendingPathComponent("package.json"))
            let manifest = try #require(try JSONSerialization.jsonObject(with: pkgData) as? [String: Any])
            #expect(manifest["vibearborShim"] as? Bool == true)
            #expect(manifest["vibearborShimSchemaVersion"] as? Int == BunShimResolver.shimSchemaVersion)
            #expect(manifest["types"] as? String == "./index.d.ts")
            let exports = try #require(manifest["exports"] as? [String: [String: String]])
            #expect(exports["."]?["types"] == "./index.d.ts")
            #expect(fm.fileExists(atPath: dest.appendingPathComponent("index.d.ts").path))
            if pkg == "rolldown" {
                #expect(exports["./parseAst"]?["types"] == "./parseAst.d.ts")
                #expect(fm.fileExists(atPath: dest.appendingPathComponent("parseAst.d.ts").path))
                #expect(fm.fileExists(atPath: dest.appendingPathComponent("utils.d.ts").path))
            }
        }

        // Seed a legacy rolldown shim stub (no schema version, no index.d.ts) and a non-shim rollup package.
        let legacyRolldown = root.appendingPathComponent("node_modules/rolldown", isDirectory: true)
        try fm.createDirectory(at: legacyRolldown, withIntermediateDirectories: true)
        try """
        {"name":"rolldown","version":"0.0.0-shim","main":"index.js","vibearborShim":true,"shimTarget":""}
        """.write(to: legacyRolldown.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let realRollup = root.appendingPathComponent("node_modules/rollup", isDirectory: true)
        try fm.createDirectory(at: realRollup, withIntermediateDirectories: true)
        let realRollupManifest = #"{"name":"rollup","version":"4.20.0","main":"dist/rollup.js"}"#
        try realRollupManifest.write(to: realRollup.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let tsLibDir = root.appendingPathComponent("node_modules/typescript/lib", isDirectory: true)
        try fm.createDirectory(at: tsLibDir, withIntermediateDirectories: true)
        try """
        module.exports = { sys: {}, executeCommandLine: function(sys) { sys.exit(0); } };
        """.write(to: tsLibDir.appendingPathComponent("typescript.js"), atomically: true, encoding: .utf8)

        let sandbox = SandboxPolicy(sandboxRoot: root.path)
        let res = TypeScriptCheckerRunner.run(
            args: ["-b", "--noEmit"],
            cwd: root.path,
            sandbox: sandbox,
            availableMemoryBytes: nil
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")

        // Legacy shim must be upgraded with index.d.ts and schema version 2.
        #expect(fm.fileExists(atPath: legacyRolldown.appendingPathComponent("index.d.ts").path))
        let upgradedData = try Data(contentsOf: legacyRolldown.appendingPathComponent("package.json"))
        let upgradedManifest = try #require(try JSONSerialization.jsonObject(with: upgradedData) as? [String: Any])
        #expect(upgradedManifest["vibearborShimSchemaVersion"] as? Int == BunShimResolver.shimSchemaVersion)

        // Real non-shim package must be left untouched.
        let untouched = try String(contentsOf: realRollup.appendingPathComponent("package.json"), encoding: .utf8)
        #expect(untouched == realRollupManifest)
        #expect(!fm.fileExists(atPath: realRollup.appendingPathComponent("index.d.ts").path))
    }

    @Test("NodeBuiltins fs supports openSync/writeSync/readSync/fstatSync/closeSync, rmdirSync, error codes, and .git/sandbox guards")
    func nodeBuiltinsVirtualFileDescriptors() throws {
        let root = try makeTempDirectory(prefix: "m84-node-fd")
        defer { try? FileManager.default.removeItem(at: root) }

        let targetPath = root.appendingPathComponent("out/fd-test.txt").path
        let gitConfigPath = root.appendingPathComponent(".git/config").path
        let outsidePath = root.deletingLastPathComponent().appendingPathComponent("escape-test.txt").path
        let runtime = VibeArborJSRuntime()
        let script = """
        const fs = require("node:fs");
        const p = \(Self.jsStringLiteral(targetPath));
        const fd = fs.openSync(p, "w");
        const wrote = fs.writeSync(fd, "hello-fd", undefined, "utf8");
        const st = fs.fstatSync(fd);
        fs.closeSync(fd);
        const rfd = fs.openSync(p, "r");
        const buf = Buffer.alloc(16);
        const n = fs.readSync(rfd, buf, 0, 16, 0);
        fs.closeSync(rfd);
        let bad = "";
        try { fs.readSync(rfd, buf, 0, 4, 0); } catch (e) { bad = e.code || ""; }
        let eexist = "";
        try { fs.openSync(p, "wx"); } catch (e) { eexist = e.code || ""; }
        let enoent = "";
        try { fs.openSync(p + ".missing", "r"); } catch (e) { enoent = e.code || ""; }
        let gitWrite = "";
        try { fs.openSync(\(Self.jsStringLiteral(gitConfigPath)), "w"); } catch (e) { gitWrite = e.code || ""; }
        let sandboxWrite = "";
        try { fs.openSync(\(Self.jsStringLiteral(outsidePath)), "w"); } catch (e) { sandboxWrite = e.code || ""; }
        let sandboxRead = "";
        try { fs.openSync(\(Self.jsStringLiteral(outsidePath)), "r"); } catch (e) { sandboxRead = e.code || ""; }
        const dirPath = p + ".dir";
        fs.mkdirSync(dirPath, { recursive: true });
        fs.copyFileSync(p, dirPath + "/a.txt");
        fs.renameSync(dirPath + "/a.txt", dirPath + "/b.txt");
        let rmdirNonEmpty = "";
        try { fs.rmdirSync(dirPath); } catch (e) { rmdirNonEmpty = e.code || ""; }
        let rmdirFile = "";
        try { fs.rmdirSync(p); } catch (e) { rmdirFile = e.code || ""; }
        fs.unlinkSync(dirPath + "/b.txt");
        fs.rmdirSync(dirPath);
        console.log(JSON.stringify({
            wrote,
            size: st.size,
            text: buf.subarray(0, n).toString("utf8"),
            bad,
            eexist,
            enoent,
            gitWrite,
            sandboxWrite,
            sandboxRead,
            rmdirNonEmpty,
            rmdirFile
        }));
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
        #expect(json["wrote"] as? Int == 8)
        #expect(json["size"] as? Int == 8)
        #expect(json["text"] as? String == "hello-fd")
        #expect(json["bad"] as? String == "EBADF")
        #expect(json["eexist"] as? String == "EEXIST")
        #expect(json["enoent"] as? String == "ENOENT")
        #expect(json["gitWrite"] as? String == "EACCES")
        #expect(json["sandboxWrite"] as? String == "EACCES")
        #expect(json["sandboxRead"] as? String == "EACCES")
        #expect(json["rmdirNonEmpty"] as? String == "ENOTEMPTY")
        #expect(json["rmdirFile"] as? String == "ENOTDIR")
    }

    private static func jsStringLiteral(_ value: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [value])
        let arr = String(decoding: data, as: UTF8.self)
        return String(arr.dropFirst().dropLast())
    }
}

// MARK: - Test Doubles

private final class RecordingOXCCompiler: JSModuleCompiling, @unchecked Sendable {
    private let lock = NSLock()
    private var modes: [JSTransformMode] = []

    var recordedModes: [JSTransformMode] {
        lock.withLock { modes }
    }

    func transform(
        source: String,
        filename: String,
        mode: JSTransformMode,
        jsxRuntime: String?,
        defineJSON: String?
    ) -> JSTransformOutput {
        lock.withLock { modes.append(mode) }
        return JSTransformOutput(exitCode: 0, code: source)
    }

    func resolve(specifier: String, fromFile: String, options: JSResolveOptions) -> String? {
        nil
    }

    func prebundleDeps(options: PrebundleOptions) -> PrebundleReport {
        PrebundleReport(exitCode: 0)
    }
}

private final class MockServeCoordinatorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var registration: BunServeRegistration?
    private var _stoppedServerIDs: [Int] = []

    var stoppedServerIDs: [Int] {
        lock.withLock { _stoppedServerIDs }
    }

    func register(_ reg: BunServeRegistration, assignedPort: UInt16) {
        reg.setBoundPort(assignedPort)
        lock.withLock {
            registration = reg
        }
    }

    func markStopped(serverID: Int) {
        lock.withLock {
            _stoppedServerIDs.append(serverID)
        }
    }

    func waitForRegistration(timeoutSeconds: TimeInterval) async throws -> BunServeRegistration {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if let reg = lock.withLock({ registration }) {
                return reg
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw NSError(domain: "M84RuntimeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for Bun.serve registration"])
    }
}
