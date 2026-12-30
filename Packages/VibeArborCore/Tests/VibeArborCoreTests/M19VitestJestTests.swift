import Foundation
import JavaScriptCore
import Testing
import VibeArborContracts
@testable import VibeArborCore

@Suite("M19 Vitest v5.1 & Jest v30.5 Parallel Unit Test Runner", .jsRuntimeGate)
struct M19VitestJestTests {
    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. Hoisting (`vi.hoisted`, `vi.mock`, `jest.mock`, `vi.doMock`, TDZ)

    @Test("Hoists vi.hoisted, vi.mock, jest.mock, vi.unmock above imports, keeps vi.doMock unhoisted, and catches TDZ captures")
    func hoistingAndTDZDiagnostics() throws {
        let root = try makeTempDirectory(prefix: "m19-hoist")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        export function greet(name: string): string {
            return `real:${name}`;
        }
        """.write(to: root.appendingPathComponent("greet.ts"), atomically: true, encoding: .utf8)

        try """
        export const value = "real-dep";
        """.write(to: root.appendingPathComponent("dep.ts"), atomically: true, encoding: .utf8)

        // 1a. vi.hoisted + vi.mock hoisted above static import
        let hoistedTest = root.appendingPathComponent("hoist.test.ts")
        try """
        import { describe, expect, test, vi } from "vitest";
        import { greet } from "./greet";

        const { mockedGreet } = await vi.hoisted(async () => ({
            mockedGreet: vi.fn((n: string) => `hoisted:${n}`),
        }));

        vi.mock("./greet", () => ({
            greet: mockedGreet,
        }));

        describe("hoisted mocks", () => {
            test("intercepts static import via vi.hoisted", () => {
                expect(greet("ada")).toBe("hoisted:ada");
                expect(mockedGreet).toHaveBeenCalledWith("ada");
            });
        });
        """.write(to: hoistedTest, atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let env = ["VIBEARBOR_SANDBOX_ROOT": root.path]

        let hoistRes = runtime.execute(
            argv: ["vitest", "run", "hoist.test.ts"],
            cwd: root.path,
            env: env
        )
        #expect(hoistRes.exitCode == 0, "stderr: \(hoistRes.stderr)\nstdout: \(hoistRes.stdout)")
        #expect(hoistRes.stdout.contains("1 pass"))

        // 1b. jest.mock hoisted above CJS require & vi.doMock stays unhoisted
        let jestMockTest = root.appendingPathComponent("jest-domock.test.ts")
        try """
        import { expect, test, vi, jest } from "vitest";
        const g = require("./greet");

        jest.mock("./greet", () => ({
            greet: (n: string) => `jest-mocked:${n}`,
        }));

        test("jest.mock ran before require", () => {
            expect(g.greet("grace")).toBe("jest-mocked:grace");
        });

        test("vi.doMock stays in place and only affects subsequent resetModules require", () => {
            const localTag = "dynamic-doMock";
            vi.doMock("./dep", () => ({ value: localTag }));
            vi.resetModules();
            const d = require("./dep");
            expect(d.value).toBe("dynamic-doMock");
        });
        """.write(to: jestMockTest, atomically: true, encoding: .utf8)

        let jestMockRes = runtime.execute(
            argv: ["jest", "jest-domock.test.ts"],
            cwd: root.path,
            env: env
        )
        #expect(jestMockRes.exitCode == 0, "stderr: \(jestMockRes.stderr)\nstdout: \(jestMockRes.stdout)")
        #expect(jestMockRes.stdout.contains("2 pass"))

        // 1c. Verify `TestMockHoister` keeps vi.doMock after local declaration & catches TDZ
        let doMockSrc = """
        import { greet } from "./greet";
        const localVal = "later";
        vi.doMock("./greet", () => ({ greet: () => localVal }));
        export const out = greet();
        """
        let doMockOut = TestMockHoister.hoistAndTransformToWorkerCJS(source: doMockSrc, filename: "dm.test.ts")
        #expect(doMockOut.exitCode == 0, "error: \(doMockOut.error ?? "")")
        let posReq = doMockOut.code.range(of: "require(\"./greet\")")?.lowerBound
        let posLocal = doMockOut.code.range(of: "const localVal")?.lowerBound
        let posDoMock = doMockOut.code.range(of: "vi.doMock")?.lowerBound
        #expect(posReq != nil && posLocal != nil && posDoMock != nil, "code:\n\(doMockOut.code)")
        if let posReq, let posLocal, let posDoMock {
            #expect(posReq < posLocal && posLocal < posDoMock)
        }

        // 1d. Unhoisted local variable capture in vi.mock triggers TDZ diagnostic
        let tdzTest = root.appendingPathComponent("tdz.test.ts")
        try """
        import { test } from "vitest";
        import { greet } from "./greet";

        const unhoistedSecret = "boom";
        vi.mock("./greet", () => ({
            greet: () => unhoistedSecret,
        }));

        test("never runs", () => {
            greet("x");
        });
        """.write(to: tdzTest, atomically: true, encoding: .utf8)

        let tdzRes = runtime.execute(
            argv: ["vitest", "run", "tdz.test.ts"],
            cwd: root.path,
            env: env
        )
        #expect(tdzRes.exitCode == 1)
        #expect(tdzRes.stderr.contains("ReferenceError: Cannot access 'unhoistedSecret' before initialization"))
    }

    // MARK: - 2. Parallel Execution Across Distinct `JSVirtualMachine` Workers & Memory Bounds

    @Test("Executes files in parallel across distinct JSVirtualMachine workers and respects --runInBand / --maxWorkers=1 / MemoryTier bounds")
    func parallelWorkerPoolAndMemoryBounds() throws {
        // Memory tier worker calculation assertions
        let gib: UInt64 = 1_073_741_824
        #expect(TestWorkerPool.recommendedWorkerCount(
            fileCount: 8, requestedMaxWorkers: nil, runInBand: false,
            physicalMemoryBytes: 8 * gib, availableMemoryBytes: 3 * gib, activeCores: 8
        ) == 2)
        #expect(TestWorkerPool.recommendedWorkerCount(
            fileCount: 8, requestedMaxWorkers: nil, runInBand: false,
            physicalMemoryBytes: 8 * gib, availableMemoryBytes: 900 * 1024 * 1024, activeCores: 8
        ) == 1)
        #expect(TestWorkerPool.recommendedWorkerCount(
            fileCount: 8, requestedMaxWorkers: nil, runInBand: false,
            physicalMemoryBytes: 16 * gib, availableMemoryBytes: 8 * gib, activeCores: 8
        ) == 4)
        #expect(TestWorkerPool.recommendedWorkerCount(
            fileCount: 8, requestedMaxWorkers: nil, runInBand: true,
            physicalMemoryBytes: 16 * gib, availableMemoryBytes: 8 * gib, activeCores: 8
        ) == 1)

        // Direct pool check verifying distinct JSVirtualMachine object identities across workers
        let files = ["a.test.ts", "b.test.ts", "c.test.ts", "d.test.ts"]
        final class VMRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var vmIDs: Set<ObjectIdentifier> = []
            private var workerIndices: Set<Int> = []
            func record(vm: JSVirtualMachine, workerIndex: Int) {
                lock.withLock {
                    vmIDs.insert(ObjectIdentifier(vm))
                    workerIndices.insert(workerIndex)
                }
            }
            func snapshot() -> (vmCount: Int, workerIndices: Set<Int>) {
                lock.withLock { (vmIDs.count, workerIndices) }
            }
        }
        let recorder = VMRecorder()

        let (reports, cancelled) = TestWorkerPool.execute(
            files: files,
            workerCount: 2,
            bail: false,
            cancelCheck: nil
        ) { filePath, workerIdx, vm in
            Thread.sleep(forTimeInterval: 0.03)
            recorder.record(vm: vm, workerIndex: workerIdx)
            return TestFileReport(
                filePath: filePath,
                passCount: 1,
                failCount: 0,
                skipCount: 0,
                durationMs: 30,
                stdout: "✓ \(filePath)\n",
                stderr: "",
                cases: [TestCaseReport(name: filePath, status: .passed)],
                workerIndex: workerIdx
            )
        }

        let snap = recorder.snapshot()
        #expect(!cancelled)
        #expect(reports.map(\.filePath) == files)
        #expect(snap.vmCount == 2)
        #expect(snap.workerIndices == [0, 1])

        // End-to-end parallel test execution via VibeArborJSRuntime + --runInBand + --maxWorkers=1
        let root = try makeTempDirectory(prefix: "m19-parallel")
        defer { try? FileManager.default.removeItem(at: root) }

        for idx in 1...4 {
            try """
            import { test, expect } from "vitest";
            (globalThis as any).__FILE_ISOLATION__ = "file-\(idx)";
            test("isolated file \(idx)", async () => {
                await new Promise((r) => setTimeout(r, 15));
                expect((globalThis as any).__FILE_ISOLATION__).toBe("file-\(idx)");
            });
            """.write(to: root.appendingPathComponent("p\(idx).test.ts"), atomically: true, encoding: .utf8)
        }

        let runtime = VibeArborJSRuntime()
        let env = ["VIBEARBOR_SANDBOX_ROOT": root.path]

        let parallelRes = runtime.execute(
            argv: ["vitest", "run", "--maxWorkers=2"],
            cwd: root.path,
            env: env
        )
        #expect(parallelRes.exitCode == 0, "stderr: \(parallelRes.stderr)")
        #expect(parallelRes.stdout.contains("4 pass"))

        let inBandRes = runtime.execute(
            argv: ["jest", "--runInBand"],
            cwd: root.path,
            env: env
        )
        #expect(inBandRes.exitCode == 0, "stderr: \(inBandRes.stderr)")
        #expect(inBandRes.stdout.contains("4 pass"))

        let maxOneRes = runtime.execute(
            argv: ["vitest", "run", "--maxWorkers=1"],
            cwd: root.path,
            env: env
        )
        #expect(maxOneRes.exitCode == 0)
        #expect(maxOneRes.stdout.contains("4 pass"))
    }

    // MARK: - 3. Snapshots (`.snap` v1, `-u`, `toThrowErrorMatchingSnapshot`, inline, sandbox)

    @Test("Supports .snap v1 creation, match, mismatch fail, -u update, toThrowErrorMatchingSnapshot, inline snapshots, and sandbox confinement")
    func snapshotsAndSandboxConfinement() throws {
        let root = try makeTempDirectory(prefix: "m19-snap")
        defer { try? FileManager.default.removeItem(at: root) }

        let snapTest = root.appendingPathComponent("view.test.ts")
        let writeSnapTest = { (version: String) in
            try """
            import { describe, expect, test } from "vitest";
            describe("snapshots", () => {
                test("renders card", () => {
                    expect({ title: "Card", version: "\(version)" }).toMatchSnapshot();
                });
                test("throws matching snapshot", () => {
                    expect(() => { throw new Error("invalid token"); }).toThrowErrorMatchingSnapshot();
                });
                test("inline snapshot matches", () => {
                    expect("hello-inline").toMatchInlineSnapshot('"hello-inline"');
                });
            });
            """.write(to: snapTest, atomically: true, encoding: .utf8)
        }
        try writeSnapTest("v1")

        let runtime = VibeArborJSRuntime()
        let env = ["VIBEARBOR_SANDBOX_ROOT": root.path]

        // 1. First run creates `.snap` v1 file
        let createRes = runtime.execute(
            argv: ["vitest", "run", "view.test.ts"],
            cwd: root.path,
            env: env
        )
        #expect(createRes.exitCode == 0, "stderr: \(createRes.stderr)\nstdout: \(createRes.stdout)")
        #expect(createRes.stdout.contains("3 pass"))

        let snapFileURL = root
            .appendingPathComponent("__snapshots__", isDirectory: true)
            .appendingPathComponent("view.test.ts.snap")
        #expect(FileManager.default.fileExists(atPath: snapFileURL.path))
        let snapContents = try String(contentsOf: snapFileURL, encoding: .utf8)
        #expect(snapContents.contains("Snapshot v1"))
        #expect(snapContents.contains("invalid token"))

        // 2. Second run matches existing `.snap`
        let matchRes = runtime.execute(
            argv: ["vitest", "run", "view.test.ts"],
            cwd: root.path,
            env: env
        )
        #expect(matchRes.exitCode == 0)
        #expect(matchRes.stdout.contains("3 pass"))

        // 3. Changing value without `-u` fails with mismatch
        try writeSnapTest("v2")
        let mismatchRes = runtime.execute(
            argv: ["vitest", "run", "view.test.ts"],
            cwd: root.path,
            env: env
        )
        #expect(mismatchRes.exitCode == 1)
        #expect(mismatchRes.stderr.contains("Snapshot mismatch"))

        // 4. Running with `-u` updates `.snap` and passes
        let updateRes = runtime.execute(
            argv: ["vitest", "run", "-u", "view.test.ts"],
            cwd: root.path,
            env: env
        )
        #expect(updateRes.exitCode == 0, "stderr: \(updateRes.stderr)")
        #expect(updateRes.stdout.contains("3 pass"))
        let updatedSnapContents = try String(contentsOf: snapFileURL, encoding: .utf8)
        #expect(updatedSnapContents.contains("v2"))

        // 5. Sandbox confinement check in SnapshotStore
        let workspace = root.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let store = SnapshotStore(sandbox: SandboxPolicy(sandboxRoot: workspace.path), cwd: workspace.path)
        let escapeOutcome = store.matchSnapshot(
            testFile: "../outside.test.ts",
            key: "escape 1",
            actualFormatted: "bad",
            updateSnapshots: true
        )
        if case let .error(msg) = escapeOutcome {
            #expect(msg.contains("sandbox error"))
        } else {
            Issue.record("Expected sandbox error for escaping snapshot path, got \(escapeOutcome)")
        }
    }

    // MARK: - 4. Fake Timers (`@sinonjs/fake-timers`)

    @Test("Supports vi/jest fake timers: useFakeTimers, advanceTimersByTime, setSystemTime, runAllTimers, getTimerCount, useRealTimers")
    func fakeTimersSupport() throws {
        let root = try makeTempDirectory(prefix: "m19-timers")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        import { afterEach, describe, expect, test, vi } from "vitest";

        describe("fake timers", () => {
            afterEach(() => {
                vi.useRealTimers();
            });

            test("advances timers and controls Date.now via setSystemTime", () => {
                vi.useFakeTimers();
                const start = new Date("2026-06-15T12:00:00.000Z");
                vi.setSystemTime(start);
                expect(Date.now()).toBe(start.getTime());

                const fired: string[] = [];
                setTimeout(() => fired.push("t1"), 100);
                setTimeout(() => fired.push("t2"), 500);
                expect(vi.getTimerCount()).toBe(2);

                vi.advanceTimersByTime(150);
                expect(fired).toEqual(["t1"]);
                expect(vi.getTimerCount()).toBe(1);

                vi.runAllTimers();
                expect(fired).toEqual(["t1", "t2"]);
                expect(vi.getTimerCount()).toBe(0);
            });

            test("supports advanceTimersByTimeAsync with microtasks", async () => {
                vi.useFakeTimers();
                let resolved = false;
                setTimeout(() => {
                    Promise.resolve().then(() => { resolved = true; });
                }, 250);
                await vi.advanceTimersByTimeAsync(250);
                expect(resolved).toBe(true);
            });
        });
        """.write(to: root.appendingPathComponent("timers.test.ts"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let res = runtime.execute(
            argv: ["vitest", "run", "timers.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)\nstdout: \(res.stdout)")
        #expect(res.stdout.contains("2 pass"))
    }

    // MARK: - 5. DOM Environment (`@vitest-environment linkedom`) + Synthetic Events + Teardown

    @Test("Installs linkedom DOM environment from @vitest-environment docblock, dispatches synthetic events, and tears down cleanly")
    func domEnvironmentAndTeardown() throws {
        let root = try makeTempDirectory(prefix: "m19-dom")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        // @vitest-environment linkedom
        import { describe, expect, test } from "vitest";

        describe("dom environment", () => {
            test("queries DOM and dispatches synthetic MouseEvent", () => {
                const container = document.createElement("div");
                const button = document.createElement("button");
                button.setAttribute("data-testid", "submit-btn");
                button.textContent = "Save";
                container.appendChild(button);
                document.body.appendChild(container);

                let clicks = 0;
                container.addEventListener("click", () => { clicks++; });

                const found = document.querySelector('[data-testid="submit-btn"]');
                expect(found).toBeDefined();
                expect(found?.textContent).toBe("Save");

                found?.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true }));
                expect(clicks).toBe(1);
                expect(typeof MutationObserver).toBe("function");
                expect(typeof getComputedStyle).toBe("function");
                expect(getComputedStyle(button).visibility).toBe("visible");

                // Ensure teardown removes document cleanly
                (globalThis as any).__vibearborDOMEnv.teardown();
                expect(typeof (globalThis as any).document).toBe("undefined");
            });
        });
        """.write(to: root.appendingPathComponent("dom.test.ts"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let res = runtime.execute(
            argv: ["vitest", "run", "dom.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)\nstdout: \(res.stdout)")
        #expect(res.stdout.contains("1 pass"))
    }

    // MARK: - 6. Config Discovery (`vitest.config.ts` & `jest.config.js`), `globals: true`, `setupFiles`

    @Test("Discovers vitest.config.ts and jest.config.js, applies globals, setupFiles, aliases, and enforces sandbox on setupFiles")
    func configDiscoveryAndSetupFiles() throws {
        // 6a. vitest.config.ts
        let vitestRoot = try makeTempDirectory(prefix: "m19-vitest-cfg")
        defer { try? FileManager.default.removeItem(at: vitestRoot) }

        try FileManager.default.createDirectory(
            at: vitestRoot.appendingPathComponent("src", isDirectory: true),
            withIntermediateDirectories: true
        )
        try """
        export const answer = 42;
        """.write(to: vitestRoot.appendingPathComponent("src/constants.ts"), atomically: true, encoding: .utf8)

        try """
        (globalThis as any).__SETUP_RAN__ = "vitest-setup-ok";
        """.write(to: vitestRoot.appendingPathComponent("setup.ts"), atomically: true, encoding: .utf8)

        try """
        import { defineConfig } from "vitest/config";
        export default defineConfig({
            resolve: {
                alias: {
                    "@": "./src",
                },
            },
            test: {
                globals: true,
                setupFiles: ["./setup.ts"],
                include: ["tests/**/*.check.ts"],
            },
        });
        """.write(to: vitestRoot.appendingPathComponent("vitest.config.ts"), atomically: true, encoding: .utf8)

        try FileManager.default.createDirectory(
            at: vitestRoot.appendingPathComponent("tests", isDirectory: true),
            withIntermediateDirectories: true
        )
        try """
        import { answer } from "@/constants";
        describe("vitest.config.ts integration", () => {
            it("loads setupFiles and resolves alias without importing vitest", () => {
                expect((globalThis as any).__SETUP_RAN__).toBe("vitest-setup-ok");
                expect(answer).toBe(42);
            });
        });
        """.write(to: vitestRoot.appendingPathComponent("tests/app.check.ts"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let vRes = runtime.execute(
            argv: ["vitest", "run"],
            cwd: vitestRoot.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": vitestRoot.path]
        )
        #expect(vRes.exitCode == 0, "stderr: \(vRes.stderr)\nstdout: \(vRes.stdout)")
        #expect(vRes.stdout.contains("1 pass"))

        // 6b. jest.config.js
        let jestRoot = try makeTempDirectory(prefix: "m19-jest-cfg")
        defer { try? FileManager.default.removeItem(at: jestRoot) }

        try """
        globalThis.__JEST_SETUP__ = true;
        """.write(to: jestRoot.appendingPathComponent("jest.setup.js"), atomically: true, encoding: .utf8)

        try """
        module.exports = {
            setupFilesAfterEnv: ["./jest.setup.js"],
            testEnvironment: "linkedom",
        };
        """.write(to: jestRoot.appendingPathComponent("jest.config.js"), atomically: true, encoding: .utf8)

        try """
        test("jest config setup & linkedom env", () => {
            expect((globalThis as any).__JEST_SETUP__).toBe(true);
            expect(typeof document).toBe("object");
        });
        """.write(to: jestRoot.appendingPathComponent("basic.test.ts"), atomically: true, encoding: .utf8)

        let jRes = runtime.execute(
            argv: ["jest"],
            cwd: jestRoot.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": jestRoot.path]
        )
        #expect(jRes.exitCode == 0, "stderr: \(jRes.stderr)\nstdout: \(jRes.stdout)")
        #expect(jRes.stdout.contains("1 pass"))

        // 6c. Sandbox confinement rejects setupFiles escaping sandboxRoot
        let sandboxedApp = jestRoot.appendingPathComponent("confined", isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxedApp, withIntermediateDirectories: true)
        try """
        module.exports = { setupFiles: ["../jest.setup.js"] };
        """.write(to: sandboxedApp.appendingPathComponent("jest.config.js"), atomically: true, encoding: .utf8)
        let escapeRes = runtime.execute(
            argv: ["jest", "--passWithNoTests"],
            cwd: sandboxedApp.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": sandboxedApp.path]
        )
        #expect(escapeRes.exitCode == 1)
        #expect(escapeRes.stderr.contains("sandbox error"))
    }

    // MARK: - 7. All Reporters (`default`, `verbose`, `dot`, `json`, `junit`, `tap`)

    @Test("Renders default, verbose, dot, json, junit (with valid XML escaping), and tap reporters")
    func allReporters() throws {
        let root = try makeTempDirectory(prefix: "m19-reporters")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        import { expect, test } from "vitest";
        test("passes <ok> & \\"quoted\\"", () => { expect(1).toBe(1); });
        test.skip("skipped case", () => {});
        test("fails <bad> & 'err'", () => { expect(1).toBe(2); });
        """.write(to: root.appendingPathComponent("rep.test.ts"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let env = ["VIBEARBOR_SANDBOX_ROOT": root.path]

        let defRes = runtime.execute(argv: ["vitest", "run", "--reporter=default"], cwd: root.path, env: env)
        #expect(defRes.exitCode == 1)
        #expect(defRes.stdout.contains("1 pass") && defRes.stdout.contains("1 fail") && defRes.stdout.contains("1 skip"))

        let verbRes = runtime.execute(argv: ["vitest", "run", "--reporter=verbose"], cwd: root.path, env: env)
        #expect(verbRes.exitCode == 1)
        #expect(verbRes.stdout.contains("FAIL rep.test.ts"))
        #expect(verbRes.stdout.contains("ms)"))

        let dotRes = runtime.execute(argv: ["vitest", "run", "--reporter=dot"], cwd: root.path, env: env)
        #expect(dotRes.exitCode == 1)
        #expect(dotRes.stdout.contains(".-F"))

        let jsonRes = runtime.execute(argv: ["jest", "--reporters=json"], cwd: root.path, env: env)
        #expect(jsonRes.exitCode == 1)
        let jsonData = try #require(jsonRes.stdout.data(using: .utf8))
        let parsed = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
        #expect(parsed?["numPassedTests"] as? Int == 1)
        #expect(parsed?["numFailedTests"] as? Int == 1)
        #expect(parsed?["numPendingTests"] as? Int == 1)
        #expect(parsed?["success"] as? Bool == false)

        let junitRes = runtime.execute(argv: ["vitest", "run", "--reporter=junit"], cwd: root.path, env: env)
        #expect(junitRes.exitCode == 1)
        #expect(junitRes.stdout.contains("<testsuites"))
        #expect(junitRes.stdout.contains("<testsuite"))
        #expect(junitRes.stdout.contains("&lt;ok&gt; &amp; &quot;quoted&quot;"))
        #expect(junitRes.stdout.contains("&lt;bad&gt; &amp; &apos;err&apos;"))
        #expect(junitRes.stdout.contains("<skipped/>"))

        let tapRes = runtime.execute(argv: ["vitest", "run", "--reporter=tap"], cwd: root.path, env: env)
        #expect(tapRes.exitCode == 1)
        #expect(tapRes.stdout.contains("TAP version 13"))
        #expect(tapRes.stdout.contains("1..3"))
        #expect(tapRes.stdout.contains("ok 1 - "))
        #expect(tapRes.stdout.contains("# SKIP"))
        #expect(tapRes.stdout.contains("not ok 3 - "))
    }

    // MARK: - 8. Full Lifecycle Modifiers & `vi` / `jest` APIs

    @Test("Supports .skipIf, .runIf, .for, .concurrent, .fails, onTestFinished, importActual, unmock, stubEnv, stubGlobal")
    func lifecycleModifiersAndMockAPIs() throws {
        let root = try makeTempDirectory(prefix: "m19-lifecycle")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        export const add = (a: number, b: number) => a + b;
        """.write(to: root.appendingPathComponent("calc.ts"), atomically: true, encoding: .utf8)

        try """
        import { afterAll, before, after, describe, expect, it, onTestFinished, test, vi } from "vitest";

        const events: string[] = [];

        describe("lifecycle modifiers", () => {
            before(() => { events.push("before"); });
            after(() => { events.push("after"); });

            test.skipIf(true)("skipped via skipIf", () => {
                throw new Error("should not run");
            });

            test.runIf(false)("skipped via runIf(false)", () => {
                throw new Error("should not run");
            });

            test.runIf(true)("runs via runIf(true)", () => {
                expect(1).toBe(1);
            });

            test.for([{ a: 2, b: 3, sum: 5 }, { a: 4, b: 6, sum: 10 }])("for $a + $b = $sum", (row) => {
                expect(row.a + row.b).toBe(row.sum);
            });

            test.fails("expected failure passes", () => {
                expect(1).toBe(2);
            });

            test.concurrent("concurrent slow", async () => {
                await new Promise((r) => setTimeout(r, 30));
                events.push("slow");
            });

            test.concurrent("concurrent fast", async () => {
                await new Promise((r) => setTimeout(r, 5));
                events.push("fast");
            });

            it("runs onTestFinished hook", () => {
                onTestFinished(() => {
                    events.push("finished-hook");
                });
                expect(events).toContain("before");
            });

            it("verifies concurrent ordering and onTestFinished", () => {
                const fastIdx = events.indexOf("fast");
                const slowIdx = events.indexOf("slow");
                expect(fastIdx).toBeGreaterThanOrEqual(0);
                expect(slowIdx).toBeGreaterThan(fastIdx);
                expect(events).toContain("finished-hook");
            });

            it("supports stubEnv, stubGlobal, importActual, unmock, resetModules", async () => {
                vi.stubEnv("VA_TEST_FLAG", "enabled");
                expect(process.env.VA_TEST_FLAG).toBe("enabled");
                vi.unstubAllEnvs();
                expect(process.env.VA_TEST_FLAG).toBeUndefined();

                vi.stubGlobal("__VA_CUSTOM_GLOBAL__", 99);
                expect((globalThis as any).__VA_CUSTOM_GLOBAL__).toBe(99);
                vi.unstubAllGlobals();
                expect((globalThis as any).__VA_CUSTOM_GLOBAL__).toBeUndefined();

                vi.doMock("./calc", () => ({ add: () => 999 }));
                vi.resetModules();
                const mockedCalc = require("./calc");
                expect(mockedCalc.add(1, 2)).toBe(999);

                const actualCalc = await vi.importActual("./calc");
                expect(actualCalc.add(1, 2)).toBe(3);

                vi.unmock("./calc");
                const unmockedCalc = require("./calc");
                expect(unmockedCalc.add(2, 5)).toBe(7);
            });
        });
        """.write(to: root.appendingPathComponent("lifecycle.test.ts"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let res = runtime.execute(
            argv: ["vitest", "run", "lifecycle.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)\nstdout: \(res.stdout)")
        #expect(res.stdout.contains("9 pass"))
        #expect(res.stdout.contains("0 fail"))
        #expect(res.stdout.contains("2 skip"))
    }

    // MARK: - 9. `jest` & `vitest` CLI Flags (`--version`, `--passWithNoTests`, `-t`, `--bail`)

    @Test("Supports jest & vitest CLI flags (--version, --passWithNoTests, -t, --bail)")
    func cliFlagsForJestAndVitest() throws {
        let root = try makeTempDirectory(prefix: "m19-cli")
        defer { try? FileManager.default.removeItem(at: root) }

        let runtime = VibeArborJSRuntime()
        let env = ["VIBEARBOR_SANDBOX_ROOT": root.path]

        let jestVer = runtime.execute(argv: ["jest", "--version"], cwd: root.path, env: env)
        #expect(jestVer.exitCode == 0)
        #expect(jestVer.stdout == "30.5.2-vibearbor-jsc\n")

        let jestShortVer = runtime.execute(argv: ["jest", "-v"], cwd: root.path, env: env)
        #expect(jestShortVer.exitCode == 0)
        #expect(jestShortVer.stdout == "30.5.2-vibearbor-jsc\n")

        let passNoTests = runtime.execute(argv: ["jest", "--passWithNoTests"], cwd: root.path, env: env)
        #expect(passNoTests.exitCode == 0)

        let vitestNoTests = runtime.execute(argv: ["vitest", "run", "--passWithNoTests"], cwd: root.path, env: env)
        #expect(vitestNoTests.exitCode == 0)

        try """
        test("alpha fails", () => { expect(1).toBe(2); });
        test("beta passes", () => { expect(2).toBe(2); });
        """.write(to: root.appendingPathComponent("cli.test.ts"), atomically: true, encoding: .utf8)

        let filterRes = runtime.execute(
            argv: ["jest", "-t", "beta", "cli.test.ts"],
            cwd: root.path,
            env: env
        )
        #expect(filterRes.exitCode == 0)
        #expect(filterRes.stdout.contains("1 pass"))

        let bailRes = runtime.execute(
            argv: ["jest", "--bail", "cli.test.ts"],
            cwd: root.path,
            env: env
        )
        #expect(bailRes.exitCode == 1)
        #expect(bailRes.stdout.contains("0 pass") && bailRes.stdout.contains("1 fail"))
    }

    // MARK: - 10. Code-Review Regression Tests

    @Test("TestConfigLoader rejects path-like alias targeting outside sandboxRoot")
    func configRejectsEscapingAliasTarget() throws {
        let root = try makeTempDirectory(prefix: "m19-alias-escape")
        defer { try? FileManager.default.removeItem(at: root) }

        let projectDir = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        try """
        export default {
            resolve: {
                alias: {
                    "@escape": "../../outside",
                },
            },
            test: {},
        };
        """.write(to: projectDir.appendingPathComponent("vitest.config.ts"), atomically: true, encoding: .utf8)

        let sandbox = SandboxPolicy(sandboxRoot: projectDir.path)
        let cfgRes = TestConfigLoader.loadConfig(
            cwd: projectDir.path,
            explicitConfigPath: nil,
            env: [:],
            sandbox: sandbox,
            urlSession: .shared,
            moduleCompiler: NoOpJSModuleCompiler()
        )
        if case let .failure(err) = cfgRes {
            #expect(err.localizedDescription.contains("sandbox error"))
        } else {
            Issue.record("Expected sandbox error for escaping alias target, got \(cfgRes)")
        }
    }

    @Test("Concurrent tests preserve per-test snapshot keys and onTestFinished hooks across await boundaries")
    func concurrentSnapshotsAndHooksIsolation() throws {
        let root = try makeTempDirectory(prefix: "m19-concurrent-snap")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        import { describe, test } from "vitest";

        const finished: string[] = [];

        describe("concurrent iso", () => {
            test.concurrent("first slow", async ({ expect, onTestFinished }) => {
                await new Promise((r) => setTimeout(r, 30));
                onTestFinished(() => { finished.push("first"); });
                expect({ id: "first" }).toMatchSnapshot();
            });

            test.concurrent("second fast", async ({ expect, onTestFinished }) => {
                await new Promise((r) => setTimeout(r, 5));
                onTestFinished(() => { finished.push("second"); });
                expect({ id: "second" }).toMatchSnapshot();
            });

            test("verify hooks ran for respective tests", ({ expect }) => {
                expect(finished).toContain("first");
                expect(finished).toContain("second");
            });
        });
        """.write(to: root.appendingPathComponent("conc-snap.test.ts"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let res = runtime.execute(
            argv: ["vitest", "run", "conc-snap.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)\nstdout: \(res.stdout)")
        #expect(res.stdout.contains("3 pass"))

        let snapPath = root
            .appendingPathComponent("__snapshots__", isDirectory: true)
            .appendingPathComponent("conc-snap.test.ts.snap")
        let snapContents = try String(contentsOf: snapPath, encoding: .utf8)
        let parsed = SnapshotStore.parseSnapshotContent(snapContents)
        #expect(parsed["concurrent iso > first slow 1"]?.contains("first") == true)
        #expect(parsed["concurrent iso > second fast 1"]?.contains("second") == true)
    }

    @Test("TestMockHoister catches TDZ inside template interpolations and ignores fake declarations in comments/strings")
    func hoisterTemplateInterpolationAndCommentHardening() {
        // 1. TDZ inside `${...}` template literal interpolation
        let tplTdzSrc = """
        import { greet } from "./greet";
        const secret = "hidden";
        vi.mock("./greet", () => ({
            greet: () => `prefix-${secret}-suffix`,
        }));
        export const x = greet();
        """
        let tplOut = TestMockHoister.hoistAndTransformToWorkerCJS(source: tplTdzSrc, filename: "tpl.test.ts")
        #expect(tplOut.exitCode == 1)
        #expect(tplOut.error == "ReferenceError: Cannot access 'secret' before initialization (mock factory is hoisted above imports)")

        // 2. `"const secret = 1"` inside string/comment must NOT suppress TDZ error
        let fakeDeclSrc = """
        import { greet } from "./greet";
        const secret = "outer";
        vi.mock("./greet", () => {
            // const secret = "comment";
            const decoy = "const secret = 1";
            return { greet: () => secret + decoy };
        });
        export const x = greet();
        """
        let fakeDeclOut = TestMockHoister.hoistAndTransformToWorkerCJS(source: fakeDeclSrc, filename: "fake.test.ts")
        #expect(fakeDeclOut.exitCode == 1)
        #expect(fakeDeclOut.error == "ReferenceError: Cannot access 'secret' before initialization (mock factory is hoisted above imports)")
    }

    @Test("CLI parses vitest --bail run and jest --testTimeout 10000 without treating flags as targets")
    func cliOrderAndTestTimeoutParsing() throws {
        let opts1 = TestRunner.parseOptions(from: ["--bail", "run"])
        #expect(opts1.bail == true)
        #expect(opts1.targets.isEmpty)

        let opts2 = TestRunner.parseOptions(from: ["--testTimeout", "10000"])
        #expect(opts2.timeoutMs == 10_000)
        #expect(opts2.targets.isEmpty)

        let opts3 = TestRunner.parseOptions(from: ["--testTimeout=7500", "suite.test.ts"])
        #expect(opts3.timeoutMs == 7_500)
        #expect(opts3.targets == ["suite.test.ts"])

        let root = try makeTempDirectory(prefix: "m19-bail-run")
        defer { try? FileManager.default.removeItem(at: root) }
        try "test('ok', () => { expect(1).toBe(1); });".write(
            to: root.appendingPathComponent("ok.test.ts"),
            atomically: true,
            encoding: .utf8
        )
        let runtime = VibeArborJSRuntime()
        let res = runtime.execute(
            argv: ["vitest", "--bail", "run"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)")
        #expect(res.stdout.contains("1 pass"))
    }

    @Test("TestReporter.renderVerbose shows FAIL when fileError is non-nil even with failCount == 0")
    func reporterVerboseShowsFailOnFileError() {
        let report = TestRunReport(
            files: [
                TestFileReport(
                    filePath: "/tmp/proj/broken.test.ts",
                    passCount: 0,
                    failCount: 0,
                    skipCount: 0,
                    durationMs: 12,
                    stdout: "",
                    stderr: "",
                    cases: [],
                    fileError: "SyntaxError: Unexpected token"
                )
            ],
            totalDurationMs: 12
        )
        let rendered = TestReporter.render(report: report, kind: .verbose, cwd: "/tmp/proj")
        #expect(rendered.stdout.contains("FAIL broken.test.ts"))
        #expect(!rendered.stdout.contains("PASS broken.test.ts"))
        #expect(rendered.stderr.contains("SyntaxError: Unexpected token"))
    }

    @Test("SnapshotStore ignores toMatchInlineSnapshot( inside strings and comments when rewriting")
    func snapshotStoreIgnoresInlineCallInStringsAndComments() throws {
        let root = try makeTempDirectory(prefix: "m19-inline-rewrite")
        defer { try? FileManager.default.removeItem(at: root) }

        let testFile = root.appendingPathComponent("inline.test.ts")
        let source = """
        // expect("x").toMatchInlineSnapshot("ignored-comment")
        const literal = "toMatchInlineSnapshot('ignored-string')";
        expect("real-value").toMatchInlineSnapshot();
        """
        try source.write(to: testFile, atomically: true, encoding: .utf8)

        let store = SnapshotStore(sandbox: SandboxPolicy(sandboxRoot: root.path), cwd: root.path)
        let outcome = store.matchInlineSnapshot(
            testFile: testFile.path,
            actualFormatted: "\"real-value\"",
            expectedInline: nil,
            callIndex: 0,
            updateSnapshots: true
        )
        #expect(outcome == .created)

        let updated = try String(contentsOf: testFile, encoding: .utf8)
        #expect(updated.contains(#"// expect("x").toMatchInlineSnapshot("ignored-comment")"#))
        #expect(updated.contains(#"const literal = "toMatchInlineSnapshot('ignored-string')";"#))
        #expect(updated.contains(#"expect("real-value").toMatchInlineSnapshot(`"real-value"`);"#))
    }

    @Test("Fake timers flush queueMicrotask and process.nextTick scheduled inside advanceTimersByTimeAsync")
    func fakeTimersFlushMicrotasksAsync() throws {
        let root = try makeTempDirectory(prefix: "m19-timer-microtask")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        import { afterEach, expect, test, vi } from "vitest";

        afterEach(() => {
            vi.useRealTimers();
        });

        test("flushes queueMicrotask and process.nextTick inside advanceTimersByTimeAsync", async () => {
            vi.useFakeTimers();
            const order: string[] = [];
            setTimeout(() => {
                order.push("timer");
                queueMicrotask(() => order.push("microtask"));
                process.nextTick(() => order.push("nextTick"));
            }, 50);

            await vi.advanceTimersByTimeAsync(50);
            expect(order).toEqual(["timer", "microtask", "nextTick"]);
        });
        """.write(to: root.appendingPathComponent("micro.test.ts"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let res = runtime.execute(
            argv: ["vitest", "run", "micro.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 0, "stderr: \(res.stderr)\nstdout: \(res.stdout)")
        #expect(res.stdout.contains("1 pass"))
    }

    @Test("bun test does not auto-load sibling vite.config.ts while vitest evaluates vite.config.ts with React/Tailwind plugin mocks")
    func toolScopedConfigDiscoveryAndVitePluginMocks() throws {
        let root = try makeTempDirectory(prefix: "m19-tool-scoped-cfg")
        defer { try? FileManager.default.removeItem(at: root) }

        try """
        import react from "@vitejs/plugin-react";
        import tailwindcss from "@tailwindcss/vite";
        import { defineConfig } from "vite";

        const sharedAlias = {
            "@app": "./src",
        };

        export default defineConfig(({ isSsrBuild }) => ({
            plugins: [react(), tailwindcss()],
            resolve: {
                alias: sharedAlias,
            },
            test: {
                alias: sharedAlias,
                globals: !isSsrBuild,
                environment: "node",
            },
        }));
        """.write(to: root.appendingPathComponent("vite.config.ts"), atomically: true, encoding: .utf8)

        let srcDir = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try "export const value = 42;\n".write(to: srcDir.appendingPathComponent("val.ts"), atomically: true, encoding: .utf8)

        try """
        import { expect, test } from "bun:test";
        test("runs cleanly without vite.config.ts", () => {
            expect(1 + 1).toBe(2);
        });
        """.write(to: root.appendingPathComponent("sample.test.ts"), atomically: true, encoding: .utf8)

        let sandbox = SandboxPolicy(sandboxRoot: root.path)

        // 1. bun test skips vite.config.ts
        let bunCfg = try TestConfigLoader.loadConfig(
            cwd: root.path,
            explicitConfigPath: nil,
            env: [:],
            sandbox: sandbox,
            urlSession: .shared,
            moduleCompiler: NoOpJSModuleCompiler(),
            invokedTool: "bun"
        ).get()
        #expect(bunCfg.configPath == nil)
        #expect(bunCfg.globals == false)

        // Even if vite.config.ts would throw at runtime, bun test must NOT evaluate it
        let runtime = VibeArborJSRuntime()
        let bunTestRes = runtime.execute(
            argv: ["bun", "test", "sample.test.ts"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(bunTestRes.exitCode == 0, "stderr: \(bunTestRes.stderr)\nstdout: \(bunTestRes.stdout)")
        #expect(bunTestRes.stdout.contains("1 pass"))

        // 2. vitest evaluates vite.config.ts with plugin mocks & defineConfig callback
        let vitestCfg = try TestConfigLoader.loadConfig(
            cwd: root.path,
            explicitConfigPath: nil,
            env: [:],
            sandbox: sandbox,
            urlSession: .shared,
            moduleCompiler: NoOpJSModuleCompiler(),
            invokedTool: "vitest"
        ).get()
        #expect(vitestCfg.configPath?.hasSuffix("/vite.config.ts") == true)
        #expect(vitestCfg.globals == true)
        #expect(vitestCfg.environment == "node")
        #expect(vitestCfg.alias["@app"]?.hasSuffix("/src") == true)
    }

    @Test("Supports spyOn ESM/CJS/builtin namespaces, new bun:test matchers, expect.extend, and live streaming without duplication")
    func spyOnNamespacesMatchersAndLiveStreaming() async throws {
        let root = try makeTempDirectory(prefix: "m19-spy-matchers-stream")
        defer { try? FileManager.default.removeItem(at: root) }

        try "export function greet(name) { return 'hi ' + name; }\n".write(
            to: root.appendingPathComponent("esm-mod.mjs"),
            atomically: true,
            encoding: .utf8
        )
        try "exports.calc = function(x) { return x * 2; };\n".write(
            to: root.appendingPathComponent("cjs-mod.cjs"),
            atomically: true,
            encoding: .utf8
        )
        try "hello".write(to: root.appendingPathComponent("sample.txt"), atomically: true, encoding: .utf8)

        try #"""
        import { describe, expect, mock, spyOn, test } from "bun:test";
        import * as esmMod from "./esm-mod.mjs";
        import * as cjsMod from "./cjs-mod.cjs";
        import * as fsPromises from "node:fs/promises";

        expect.extend({
          toBeDivisibleBy(received, divisor) {
            const pass = received % divisor === 0;
            return {
              pass,
              message: () => `expected ${received} ${this.isNot ? "not " : ""}to be divisible by ${divisor}`,
            };
          },
        });

        describe("spyOn & matchers", () => {
          test("spies on ESM, CJS, and node:fs/promises namespaces and restores cleanly", async () => {
            const s1 = spyOn(esmMod, "greet").mockReturnValue("mocked-esm");
            expect(esmMod.greet("a")).toBe("mocked-esm");
            expect(s1).toHaveBeenNthCalledWith(1, "a");
            expect(s1).toHaveReturned();
            expect(s1).toHaveReturnedTimes(1);
            expect(s1).toHaveReturnedWith("mocked-esm");
            expect(s1).toHaveLastReturnedWith("mocked-esm");
            expect(s1).toHaveNthReturnedWith(1, "mocked-esm");

            const s2 = spyOn(cjsMod, "calc").mockReturnValue(99);
            expect(cjsMod.calc(3)).toBe(99);

            const s3 = spyOn(fsPromises, "readFile").mockResolvedValue("stub-content");
            expect(await fsPromises.readFile("./sample.txt", "utf8")).toBe("stub-content");

            mock.restore();
            expect(esmMod.greet("b")).toBe("hi b");
            expect(cjsMod.calc(3)).toBe(6);
            expect(await fsPromises.readFile("./sample.txt", "utf8")).toBe("hello");
          });

          test("supports extended bun:test matchers and expect.assertions", () => {
            expect.assertions(19);
            expect("hello world").toStartWith("hello");
            expect("hello world").toEndWith("world");
            expect("hello world").toInclude("lo wo");
            expect("ababab").toIncludeRepeated("ab", 3);
            expect("foo bar baz").toIncludeMultiple(["foo", "baz"]);
            expect(2).toBeOneOf([1, 2, 3]);
            expect("").toBeEmpty();
            expect("abc").toBeString();
            expect([1, 2]).toBeArrayOfSize(2);
            expect(true).toBeTrue();
            expect(false).toBeFalse();
            expect(42).toBePositive();
            expect(5).toBeWithin(1, 10);
            expect({ a: 1, b: 2 }).toContainKey("a");
            expect({ a: 1, b: 2 }).toContainKeys(["a", "b"]);
            expect({ a: 1, b: 2 }).toContainEntry(["b", 2]);
            expect([1, 2, 3]).toIncludeSameMembers([3, 1, 2]);
            expect(10).toSatisfy((n) => n > 5);
            expect(12).toBeDivisibleBy(4);
          });

          test("asymmetric closeTo and not matchers", () => {
            expect({ val: 1.001, msg: "alpha", list: [1, 2] }).toEqual({
              val: expect.closeTo(1.0, 2),
              msg: expect.not.stringContaining("beta"),
              list: expect.not.arrayContaining([9]),
            });
          });
        });
        """#.write(to: root.appendingPathComponent("parity.test.ts"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let env = ["VIBEARBOR_SANDBOX_ROOT": root.path]

        // 1. bun test streaming
        let bunChunks = LockedStringBuffer()
        let bunRes = await runtime.executeAsync(
            argv: ["bun", "test", "parity.test.ts"],
            cwd: root.path,
            env: env,
            onStreamOutput: { chunk in bunChunks.append(chunk) }
        )
        let bunStreamed = bunChunks.joined()
        #expect(bunRes.exitCode == 0, "bun streamed:\n\(bunStreamed)\nstderr:\(bunRes.stderr)")
        #expect(bunRes.stdout.isEmpty)
        #expect(bunStreamed.contains("bun test"))
        #expect(bunStreamed.contains("3 pass"))
        #expect(bunStreamed.contains("expect() calls"))

        // 2. vitest streaming
        let vitestChunks = LockedStringBuffer()
        let vitestRes = await runtime.executeAsync(
            argv: ["vitest", "run", "parity.test.ts"],
            cwd: root.path,
            env: env,
            onStreamOutput: { chunk in vitestChunks.append(chunk) }
        )
        let vitestStreamed = vitestChunks.joined()
        #expect(vitestRes.exitCode == 0, "vitest streamed:\n\(vitestStreamed)")
        #expect(vitestRes.stdout.isEmpty)
        #expect(vitestStreamed.contains("RUN  v5.1.0"))
        #expect(vitestStreamed.contains("Test Files"))

        // 3. jest streaming
        let jestChunks = LockedStringBuffer()
        let jestRes = await runtime.executeAsync(
            argv: ["jest", "parity.test.ts"],
            cwd: root.path,
            env: env,
            onStreamOutput: { chunk in jestChunks.append(chunk) }
        )
        let jestStreamed = jestChunks.joined()
        #expect(jestRes.exitCode == 0, "jest streamed:\n\(jestStreamed)")
        #expect(jestRes.stdout.isEmpty)
        #expect(jestStreamed.contains("PASS"))
        #expect(jestStreamed.contains("Test Suites:"))
    }

    @Test("Step 4: vi.stubGlobal hardening, toMatchFileSnapshot, rootDir/testRegex/env/domURL, DOM Storage & Location, and Vite plugin mocks")
    func testStep4VitestJestConfigDOMAndFileSnapshots() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeArborStep4Test-\(UUID().uuidString)")
        let srcDir = root.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Jest config with rootDir, testRegex, <rootDir> setupFilesAfterEnv, env, testEnvironmentOptions.url
        try #"""
        module.exports = {
          rootDir: "src",
          testRegex: ".*\\.spec\\.ts$",
          setupFilesAfterEnv: ["<rootDir>/setup.ts"],
          testEnvironment: "jsdom",
          testEnvironmentOptions: {
            url: "https://app.example.test:8443/dashboard?tab=1#top"
          },
          env: {
            STEP4_CFG_FLAG: "enabled"
          }
        };
        """#.write(to: root.appendingPathComponent("jest.config.js"), atomically: true, encoding: .utf8)

        try #"""
        globalThis.__setupRan = true;
        """#.write(to: srcDir.appendingPathComponent("setup.ts"), atomically: true, encoding: .utf8)

        // Ignored non-matching file outside testRegex / rootDir
        try #"""
        throw new Error("Should not be discovered when rootDir=src and testRegex matches .spec.ts");
        """#.write(to: root.appendingPathComponent("ignored.test.ts"), atomically: true, encoding: .utf8)

        try #"""
        import { describe, test, expect, vi } from "vitest";

        describe("step4 parity", () => {
          test("vi.stubGlobal works on Web globals and restores cleanly", () => {
            const origURL = globalThis.URL;
            const origFetch = globalThis.fetch;
            vi.stubGlobal("fetch", () => "mocked-fetch");
            vi.stubGlobal("URL", function FakeURL() { return { mocked: true }; });
            expect(globalThis.fetch()).toBe("mocked-fetch");
            expect(new globalThis.URL()).toEqual({ mocked: true });
            vi.unstubAllGlobals();
            expect(globalThis.fetch).toBe(origFetch);
            expect(globalThis.URL).toBe(origURL);
          });

          test("projectConfig env, DOM localStorage/sessionStorage, and domURL location/history", () => {
            expect(globalThis.__setupRan).toBe(true);
            expect(process.env.STEP4_CFG_FLAG).toBe("enabled");

            localStorage.setItem("theme", "dark");
            expect(localStorage.length).toBe(1);
            expect(localStorage.key(0)).toBe("theme");
            expect(localStorage.getItem("theme")).toBe("dark");
            localStorage.removeItem("theme");
            expect(localStorage.getItem("theme")).toBeNull();
            sessionStorage.setItem("s", "1");
            sessionStorage.clear();
            expect(sessionStorage.length).toBe(0);

            expect(window.location.href).toBe("https://app.example.test:8443/dashboard?tab=1#top");
            expect(window.location.pathname).toBe("/dashboard");
            expect(document.URL).toBe("https://app.example.test:8443/dashboard?tab=1#top");
            history.pushState({ page: 2 }, "", "/settings?view=pro");
            expect(window.location.pathname).toBe("/settings");
            expect(window.location.search).toBe("?view=pro");
          });

          test("toMatchFileSnapshot creates, matches, fails mismatch, and updates", async () => {
            await expect("alpha\nbeta\n").toMatchFileSnapshot("snapshots/sample.txt");
            await expect("alpha\nbeta\n").toMatchFileSnapshot("snapshots/sample.txt");
            await expect(Promise.resolve("alpha\nbeta\n")).resolves.toMatchFileSnapshot("snapshots/sample.txt");
          });
        });
        """#.write(to: srcDir.appendingPathComponent("app.spec.ts"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let env = ["VIBEARBOR_SANDBOX_ROOT": root.path]

        // Run Jest discovery + execution
        let jestRes = await runtime.executeAsync(argv: ["jest"], cwd: root.path, env: env)
        #expect(jestRes.exitCode == 0, "stdout:\n\(jestRes.stdout)\nstderr:\n\(jestRes.stderr)")
        #expect(jestRes.stdout.contains("3 pass"), "stdout:\n\(jestRes.stdout)")

        // Snapshot file was written cleanly
        let snapFile = srcDir.appendingPathComponent("snapshots/sample.txt")
        #expect((try? String(contentsOf: snapFile, encoding: .utf8)) == "alpha\nbeta\n")

        // Mismatch fails when content changes without -u
        try "changed\n".write(to: snapFile, atomically: true, encoding: .utf8)
        let mismatchRes = await runtime.executeAsync(argv: ["jest"], cwd: root.path, env: env)
        #expect(mismatchRes.exitCode == 1)
        #expect(mismatchRes.stderr.contains("File snapshot mismatch") || mismatchRes.stdout.contains("File snapshot mismatch"))

        // -u updates the file snapshot cleanly
        let updateRes = await runtime.executeAsync(argv: ["jest", "-u"], cwd: root.path, env: env)
        #expect(updateRes.exitCode == 0, "stdout:\n\(updateRes.stdout)\nstderr:\n\(updateRes.stderr)")
        #expect((try? String(contentsOf: snapFile, encoding: .utf8)) == "alpha\nbeta\n")

        // 2. Vitest config importing extra Vite plugins
        let vitestDir = root.appendingPathComponent("vitest-plugins")
        try FileManager.default.createDirectory(at: vitestDir, withIntermediateDirectories: true)
        try #"""
        import { defineConfig } from "vitest/config";
        import svgr from "vite-plugin-svgr";
        import vue from "@vitejs/plugin-vue";
        import tsconfigPaths from "vite-tsconfig-paths";
        import { VitePWA } from "vite-plugin-pwa";
        import dts from "vite-plugin-dts";

        export default defineConfig({
          plugins: [svgr(), vue(), tsconfigPaths(), VitePWA(), dts()],
          test: {
            globals: true,
            env: { VITEST_PLUGIN_CFG: "ok" }
          }
        });
        """#.write(to: vitestDir.appendingPathComponent("vitest.config.ts"), atomically: true, encoding: .utf8)
        let cfgRes = TestConfigLoader.loadConfig(
            cwd: vitestDir.path,
            explicitConfigPath: nil,
            env: [:],
            sandbox: SandboxPolicy(sandboxRoot: root.path),
            urlSession: .shared,
            moduleCompiler: NoOpJSModuleCompiler(),
            invokedTool: "vitest"
        )
        switch cfgRes {
        case let .success(cfg):
            #expect(cfg.globals == true)
            #expect(cfg.env["VITEST_PLUGIN_CFG"] == "ok")
        case let .failure(err):
            Issue.record("Unexpected vitest.config.ts load failure: \(err)")
        }
    }

    @Test("Wave C: async vi.mock(importOriginal), bare dual-entry ESM/CJS mock interception, DOM EventTarget/PopStateEvent/value setter/details.open")
    func testWaveCMocksDualEntryAndDOMPrimitives() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeArborWaveCTest-\(UUID().uuidString)")
        let dualPkgDir = root.appendingPathComponent("node_modules/dual-mock-pkg")
        let fakeViteDir = root.appendingPathComponent("node_modules/vite")
        try FileManager.default.createDirectory(at: dualPkgDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeViteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Dual ESM/CJS package on disk (`require` -> cjs.cjs, `import` -> esm.mjs)
        try #"""
        {
          "name": "dual-mock-pkg",
          "version": "1.0.0",
          "exports": {
            ".": {
              "import": "./esm.mjs",
              "require": "./cjs.cjs"
            }
          }
        }
        """#.write(to: dualPkgDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try "export const flavor = 'actual-esm';\n".write(to: dualPkgDir.appendingPathComponent("esm.mjs"), atomically: true, encoding: .utf8)
        try "exports.flavor = 'actual-cjs';\n".write(to: dualPkgDir.appendingPathComponent("cjs.cjs"), atomically: true, encoding: .utf8)

        // Installed `vite` package on disk that throws if ever actually loaded (e.g. rollup native)
        try #"""
        { "name": "vite", "version": "8.0.0", "exports": { ".": { "import": "./esm.mjs", "require": "./cjs.cjs" } } }
        """#.write(to: fakeViteDir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
        try "throw new Error('Actual vite ESM should have been intercepted by mock');\n".write(to: fakeViteDir.appendingPathComponent("esm.mjs"), atomically: true, encoding: .utf8)
        try "throw new Error('Actual vite CJS should have been intercepted by mock');\n".write(to: fakeViteDir.appendingPathComponent("cjs.cjs"), atomically: true, encoding: .utf8)

        // vite.config.ts importing from `vite` even though `node_modules/vite` exists on disk
        try #"""
        import { defineConfig } from "vite";
        export default defineConfig({
          test: {
            globals: true,
            environment: "jsdom"
          }
        });
        """#.write(to: root.appendingPathComponent("vite.config.ts"), atomically: true, encoding: .utf8)

        try #"""
        export const originalValue = 42;
        export const keepMe = "kept";
        """#.write(to: root.appendingPathComponent("target.js"), atomically: true, encoding: .utf8)

        try #"""
        module.exports = function orig() { return "orig"; };
        """#.write(to: root.appendingPathComponent("fn-export.cjs"), atomically: true, encoding: .utf8)

        try #"""
        import { describe, test, expect, vi } from "vitest";
        import { originalValue, keepMe } from "./target.js";
        import fnExport from "./fn-export.cjs";
        import { flavor } from "dual-mock-pkg";

        vi.mock("./target.js", async (importOriginal) => {
          const actual = await importOriginal();
          return { ...actual, originalValue: 99, added: true };
        });

        vi.mock("./fn-export.cjs", async () => {
          return () => "resolved-fn";
        });

        vi.mock("dual-mock-pkg", () => ({ flavor: "mocked-bare" }));

        describe("wave c", () => {
          test("async importOriginal unwraps Promise exports and preserves function-valued exports", () => {
            expect(originalValue).toBe(99);
            expect(keepMe).toBe("kept");
            expect(typeof fnExport).toBe("function");
            expect(fnExport()).toBe("resolved-fn");
          });

          test("bare specifier mock intercepts dual-entry ESM/CJS package", () => {
            expect(flavor).toBe("mocked-bare");
          });

          test("window EventTarget, location setter, PopStateEvent, input/textarea/select value setters, and details.open work", () => {
            window.location = "http://localhost/updated?tab=1";
            expect(window.location.pathname).toBe("/updated");
            expect(location.search).toBe("?tab=1");

            const seen = [];
            const handler = (ev) => seen.push({ type: ev.type, state: ev.state ?? null });
            window.addEventListener("popstate", handler);
            window.dispatchEvent(new PopStateEvent("popstate", { state: { page: 2 } }));
            window.dispatchEvent(new Event("popstate"));
            window.removeEventListener("popstate", handler);
            window.dispatchEvent(new Event("popstate"));
            expect(seen).toEqual([
              { type: "popstate", state: { page: 2 } },
              { type: "popstate", state: null },
            ]);

            const inputSetter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value")?.set;
            const taSetter = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value")?.set;
            const selSetter = Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, "value")?.set;
            expect(typeof inputSetter).toBe("function");
            expect(typeof taSetter).toBe("function");
            expect(typeof selSetter).toBe("function");

            const sel = document.createElement("select");
            const optA = document.createElement("option");
            optA.value = "a";
            const optB = document.createElement("option");
            optB.value = "b";
            sel.appendChild(optA);
            sel.appendChild(optB);
            selSetter.call(sel, "b");
            expect(sel.value).toBe("b");

            const details = document.createElement("details");
            const summary = document.createElement("summary");
            summary.textContent = "Toggle";
            details.appendChild(summary);
            document.body.appendChild(details);
            expect(details.open).toBe(false);
            details.open = true;
            expect(details.hasAttribute("open")).toBe(true);
            summary.dispatchEvent(new MouseEvent("click", { bubbles: true }));
            expect(details.open).toBe(false);
          });
        });
        """#.write(to: root.appendingPathComponent("wavec.test.js"), atomically: true, encoding: .utf8)

        let runtime = VibeArborJSRuntime()
        let res = await runtime.executeAsync(
            argv: ["vitest", "run", "wavec.test.js"],
            cwd: root.path,
            env: ["VIBEARBOR_SANDBOX_ROOT": root.path]
        )
        #expect(res.exitCode == 0, "stdout:\n\(res.stdout)\nstderr:\n\(res.stderr)")
        #expect(res.stdout.contains("3 pass"), "stdout:\n\(res.stdout)")
    }
}

private final class LockedStringBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [String] = []
    func append(_ s: String) { lock.withLock { chunks.append(s) } }
    func joined() -> String { lock.withLock { chunks.joined() } }
}
