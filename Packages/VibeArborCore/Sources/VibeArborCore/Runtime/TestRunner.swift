import Foundation
import JavaScriptCore
import VibeArborContracts

/// Options parsed for `bun test` / `vitest` runs.
struct TestRunOptions: Sendable {
    var targets: [String] = []
    var bail: Bool = false
    var timeoutMs: Int = 5_000
    var testNamePattern: String? = nil
    var preloadFiles: [String] = []
}

/// Unified `bun:test` and `vitest` test runner executing each file in an isolated `JSSession` inside `autoreleasepool`.
final class TestRunner {
    private unowned let session: JSSession
    var activeFilePath: String?

    init(session: JSSession) {
        self.session = session
    }

    @discardableResult
    static func installStub(on context: JSContext, session: JSSession) -> TestRunner {
        if let existing = session.testRunnerBridge {
            return existing
        }
        let runner = TestRunner(session: session)
        session.testRunnerBridge = runner
        runner.install(on: context)
        return runner
    }

    func install(on context: JSContext) {
        let registerMockModule: @convention(block) (String, JSValue) -> Void = { [weak self] specifier, factory in
            guard let self else { return }
            let fromFile = self.activeFilePath
                ?? self.session.moduleLoader?.currentEntrypointPath
                ?? (self.session.cwd as NSString).appendingPathComponent("index.ts")
            self.session.moduleLoader?.registerModuleMock(specifier: specifier, fromFile: fromFile, factory: factory)
        }

        let clearMockModules: @convention(block) () -> Void = { [weak self] in
            self?.session.moduleLoader?.clearModuleMocks()
        }

        let warnUnsupported: @convention(block) (String) -> Void = { [weak self] msg in
            self?.session.appendStderr("Warning: \(msg)\n")
        }

        context.setObject(registerMockModule, forKeyedSubscript: "__vaRegisterModuleMock" as NSString)
        context.setObject(clearMockModules, forKeyedSubscript: "__vaClearModuleMocks" as NSString)
        context.setObject(warnUnsupported, forKeyedSubscript: "__vaTestWarning" as NSString)
        session.lastError = nil
        _ = context.evaluateScript(Self.testHarnessJS)
        if let err = session.lastError {
            session.appendStderr("TestRunner harness error: \(err)\n")
        }
    }

    func testModuleExports(specifier: String, in context: JSContext) -> JSValue? {
        if specifier == "vitest" {
            return context.objectForKeyedSubscript("__vaVitestModule")
        }
        if specifier == "node:test" {
            return context.objectForKeyedSubscript("__vaNodeTestModule")
        }
        return context.objectForKeyedSubscript("__vaBunTestModule")
    }

    // MARK: - CLI Execution

    static func parseOptions(from args: [String], preloads: [String] = []) -> TestRunOptions {
        var opts = TestRunOptions()
        opts.preloadFiles = preloads
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "run" && opts.targets.isEmpty && i == 0 {
                // `vitest run ...`
                i += 1
                continue
            }
            if arg == "--bail" || arg == "-b" {
                opts.bail = true
            } else if arg == "--timeout", i + 1 < args.count {
                if let ms = Int(args[i + 1]), ms > 0 { opts.timeoutMs = ms }
                i += 2
                continue
            } else if arg.hasPrefix("--timeout=") {
                let raw = String(arg.dropFirst("--timeout=".count))
                if let ms = Int(raw), ms > 0 { opts.timeoutMs = ms }
            } else if (arg == "-t" || arg == "--test-name-pattern"), i + 1 < args.count {
                opts.testNamePattern = args[i + 1]
                i += 2
                continue
            } else if arg.hasPrefix("--test-name-pattern=") {
                opts.testNamePattern = String(arg.dropFirst("--test-name-pattern=".count))
            } else if !arg.hasPrefix("-") {
                opts.targets.append(arg)
            }
            i += 1
        }
        return opts
    }

    static func runTests(
        options: TestRunOptions,
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        urlSession: URLSession,
        moduleCompiler: any JSModuleCompiling,
        invokedTool: String = "bun",
        stripTypesEnabled: Bool = true,
        resolveConditions: [String]? = nil,
        cancelCheck: (@Sendable () -> Bool)? = nil
    ) -> JSExecutionResult {
        let files: [String]
        switch discoverTestFiles(targets: options.targets, cwd: cwd, sandbox: sandbox) {
        case let .success(found):
            files = found
        case let .failure(err):
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
        }

        if files.isEmpty {
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: no test files found\n")
        }

        var totalPass = 0
        var totalFail = 0
        var totalSkip = 0
        var stdout = ""
        var stderr = ""
        let testTimeoutSec = max(0.05, Double(options.timeoutMs) / 1000.0)

        for file in files {
            if cancelCheck?() == true {
                stderr += "Test run cancelled.\n"
                return JSExecutionResult(exitCode: 130, stdout: stdout, stderr: stderr)
            }
            if options.bail && totalFail > 0 {
                break
            }

            let fileResult: (pass: Int, fail: Int, skip: Int, out: String, err: String, cancelled: Bool) = autoreleasepool {
                guard let session = JSSession(
                    cwd: cwd,
                    argv: [invokedTool, "test", file],
                    env: env,
                    sandbox: sandbox,
                    urlSession: urlSession,
                    moduleCompiler: moduleCompiler,
                    invokedTool: invokedTool,
                    stripTypesEnabled: stripTypesEnabled,
                    resolveConditions: resolveConditions
                ) else {
                    return (0, 1, 0, "", "error: failed to create JSContext for '\(file)'\n", false)
                }
                defer { session.closeAll() }

                guard let runner = session.eventLoop.performSync({
                    TestRunner.installStub(on: session.context, session: session)
                }) else {
                    return (0, 1, 0, "", "error: event loop stopped while initializing runner for '\(file)'\n", false)
                }

                // Load optional preload files
                for preload in options.preloadFiles {
                    _ = session.eventLoop.performSync {
                        if case let .success(safePreload) = session.sandbox.resolvePath(preload, relativeTo: cwd) {
                            runner.activeFilePath = safePreload
                        }
                        session.moduleLoader?.loadEntry(filePath: preload)
                    }
                    if let loadErr = session.lastError {
                        let snap = session.snapshotOutput()
                        return (0, 1, 0, snap.stdout, snap.stderr + "✗ preload '\(preload)': \(loadErr)\n", false)
                    }
                }

                // Load test file through ModuleLoader (supports multi-file ESM/CJS imports)
                _ = session.eventLoop.performSync {
                    runner.activeFilePath = file
                    session.moduleLoader?.loadEntry(filePath: file)
                }

                if let loadErr = session.lastError {
                    let snap = session.snapshotOutput()
                    return (0, 1, 0, snap.stdout, snap.stderr + "✗ \(file): \(loadErr)\n", false)
                }

                let plan = runner.preparePlan(pattern: options.testNamePattern)
                var fPass = 0
                var fFail = 0
                var fSkip = 0

                for step in plan {
                    if cancelCheck?() == true {
                        let snap = session.snapshotOutput()
                        return (fPass, fFail, fSkip, snap.stdout, snap.stderr + "Test run cancelled.\n", true)
                    }
                    if options.bail && fFail > 0 {
                        break
                    }
                    if step.skipped {
                        fSkip += 1
                        session.appendStdout("○ \(step.label) (skipped)\n")
                        continue
                    }

                    session.lastError = nil
                    session.eventLoop.performSync {
                        _ = session.context.objectForKeyedSubscript("__vaStartPlanStep")?.call(withArguments: [step.index])
                    }

                    let drainOutcome = session.drainUntilIdle(timeout: testTimeoutSec, cancelCheck: cancelCheck)
                    if drainOutcome == .cancelled {
                        let snap = session.snapshotOutput()
                        return (fPass, fFail, fSkip, snap.stdout, snap.stderr + "Test run cancelled.\n", true)
                    }

                    let asyncError = session.lastError
                    let stepOutcome = session.eventLoop.performSync { () -> (settled: Bool, error: String?) in
                        let state = session.context.objectForKeyedSubscript("__vaGetStepState")?.call(withArguments: [])
                        let settled = state?.objectForKeyedSubscript("settled")?.toBool() ?? false
                        let errVal = state?.objectForKeyedSubscript("error")
                        let errStr: String? = (errVal != nil && !errVal!.isNull && !errVal!.isUndefined) ? errVal!.toString() : nil
                        return (settled, errStr)
                    } ?? (settled: false, error: "Event loop stopped")

                    let effectiveError: String?
                    if drainOutcome == .timedOut {
                        effectiveError = "Timed out after \(options.timeoutMs)ms"
                    } else if let err = stepOutcome.error {
                        effectiveError = err
                    } else if let asyncError {
                        effectiveError = asyncError
                    } else if !stepOutcome.settled {
                        effectiveError = "Async test/hook promise did not settle"
                    } else {
                        effectiveError = nil
                    }

                    if step.kind == "test" {
                        if let effectiveError {
                            fFail += 1
                            session.appendStderr("✗ \(step.label): \(effectiveError)\n")
                        } else {
                            fPass += 1
                            session.appendStdout("✓ \(step.label)\n")
                        }
                    } else if let effectiveError {
                        // Hook failure (`beforeAll` / `afterAll`)
                        fFail += 1
                        session.appendStderr("✗ \(step.label) (\(step.kind)): \(effectiveError)\n")
                    }
                }

                let snap = session.snapshotOutput()
                return (fPass, fFail, fSkip, snap.stdout, snap.stderr, false)
            }

            totalPass += fileResult.pass
            totalFail += fileResult.fail
            totalSkip += fileResult.skip
            stdout += fileResult.out
            stderr += fileResult.err

            if fileResult.cancelled {
                return JSExecutionResult(exitCode: 130, stdout: stdout, stderr: stderr)
            }
        }

        stdout += "\n \(totalPass) pass\n \(totalFail) fail\n"
        if totalSkip > 0 {
            stdout += " \(totalSkip) skip\n"
        }
        return JSExecutionResult(exitCode: totalFail > 0 ? 1 : 0, stdout: stdout, stderr: stderr)
    }

    private struct PlanStep {
        let index: Int
        let kind: String
        let label: String
        let skipped: Bool
    }

    private func preparePlan(pattern: String?) -> [PlanStep] {
        session.eventLoop.performSync {
            guard let ctx = self.session.context,
                  let fn = ctx.objectForKeyedSubscript("__vaBuildExecutionPlan"),
                  let arr = fn.call(withArguments: [pattern as Any])
            else {
                return []
            }
            let len = Int(arr.objectForKeyedSubscript("length")?.toInt32() ?? 0)
            var steps: [PlanStep] = []
            steps.reserveCapacity(len)
            for i in 0..<len {
                guard let item = arr.atIndex(i) else { continue }
                let idx = Int(item.objectForKeyedSubscript("index")?.toInt32() ?? Int32(i))
                let kind = item.objectForKeyedSubscript("kind")?.toString() ?? "test"
                let label = item.objectForKeyedSubscript("label")?.toString() ?? ""
                let skipped = item.objectForKeyedSubscript("skipped")?.toBool() ?? false
                steps.append(PlanStep(index: idx, kind: kind, label: label, skipped: skipped))
            }
            return steps
        } ?? []
    }

    // MARK: - Test File Discovery

    static func discoverTestFiles(
        targets: [String],
        cwd: String,
        sandbox: SandboxPolicy
    ) -> Result<[String], SandboxError> {
        let fm = FileManager.default
        let searchRoots: [String]
        if targets.isEmpty {
            searchRoots = [cwd]
        } else {
            var resolvedRoots: [String] = []
            for target in targets {
                switch sandbox.resolvePath(target, relativeTo: cwd) {
                case let .success(p):
                    resolvedRoots.append(p)
                case let .failure(err):
                    return .failure(err)
                }
            }
            searchRoots = resolvedRoots
        }

        var collected: [String] = []
        for root in searchRoots {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root, isDirectory: &isDir) else { continue }
            if !isDir.boolValue {
                collected.append(root)
                continue
            }
            guard let enumerator = fm.enumerator(atPath: root) else { continue }
            while let rel = enumerator.nextObject() as? String {
                if rel.hasPrefix("node_modules/") || rel.hasPrefix(".git/") || rel.contains("/node_modules/") {
                    continue
                }
                let name = (rel as NSString).lastPathComponent
                if name.hasSuffix(".test.ts") || name.hasSuffix(".test.tsx")
                    || name.hasSuffix(".test.js") || name.hasSuffix(".test.jsx")
                    || name.hasSuffix(".test.mts") || name.hasSuffix(".test.mjs")
                    || name.hasSuffix(".test.cts") || name.hasSuffix(".test.cjs")
                    || name.hasSuffix(".spec.ts") || name.hasSuffix(".spec.tsx")
                    || name.hasSuffix(".spec.js") || name.hasSuffix(".spec.jsx")
                    || name.hasSuffix(".spec.mts") || name.hasSuffix(".spec.mjs")
                    || name.hasSuffix(".spec.cts") || name.hasSuffix(".spec.cjs")
                {
                    let full = (root as NSString).appendingPathComponent(rel)
                    if case let .success(safePath) = sandbox.resolvePath(full, relativeTo: cwd) {
                        collected.append(safePath)
                    }
                }
            }
        }
        return .success(collected.sorted())
    }

    // MARK: - Unified `bun:test` & `vitest` JS Harness

    private static let testHarnessJS = """
    var __vaSuiteStack = [];
    var __vaRootSuite = {
        name: "",
        fullName: "",
        skip: false,
        only: false,
        beforeAll: [],
        afterAll: [],
        beforeEach: [],
        afterEach: [],
        children: [],
        tests: []
    };
    __vaSuiteStack.push(__vaRootSuite);

    function __vaCurrentSuite() {
        return __vaSuiteStack[__vaSuiteStack.length - 1];
    }

    function __vaCreateSuite(name, fn, opts) {
        opts = opts || {};
        var parent = __vaCurrentSuite();
        var fullName = parent.fullName ? (parent.fullName + " > " + name) : name;
        var suite = {
            name: String(name),
            fullName: fullName,
            skip: parent.skip || Boolean(opts.skip),
            only: Boolean(opts.only),
            beforeAll: [],
            afterAll: [],
            beforeEach: [],
            afterEach: [],
            children: [],
            tests: []
        };
        parent.children.push(suite);
        __vaSuiteStack.push(suite);
        try {
            fn();
        } finally {
            __vaSuiteStack.pop();
        }
    }

    function describe(name, fn) { __vaCreateSuite(name, fn, {}); }
    describe.skip = function(name, fn) { __vaCreateSuite(name, fn, { skip: true }); };
    describe.only = function(name, fn) { __vaCreateSuite(name, fn, { only: true }); };
    describe.each = function(table) {
        var args = Array.prototype.slice.call(arguments);
        var rows = __vaParseEachTable.apply(undefined, args);
        return function(title, fn) {
            for (var i = 0; i < rows.length; i++) {
                (function(row, idx) {
                    var label = __vaFormatEachTitle(title, row, idx);
                    describe(label, function() {
                        if (Array.isArray(row)) fn.apply(undefined, row);
                        else fn(row);
                    });
                })(rows[i], i);
            }
        };
    };

    function beforeAll(fn) { __vaCurrentSuite().beforeAll.push(fn); }
    function afterAll(fn) { __vaCurrentSuite().afterAll.push(fn); }
    function beforeEach(fn) { __vaCurrentSuite().beforeEach.push(fn); }
    function afterEach(fn) { __vaCurrentSuite().afterEach.push(fn); }

    function __vaRegisterTest(name, fn, opts) {
        opts = opts || {};
        var suite = __vaCurrentSuite();
        suite.tests.push({
            name: String(name),
            fn: fn,
            skip: suite.skip || Boolean(opts.skip),
            only: Boolean(opts.only)
        });
    }

    function test(name, fn) { __vaRegisterTest(name, fn, {}); }
    test.skip = function(name, fn) { __vaRegisterTest(name, fn || function() {}, { skip: true }); };
    test.todo = function(name) { __vaRegisterTest(name + " [todo]", function() {}, { skip: true }); };
    test.only = function(name, fn) { __vaRegisterTest(name, fn, { only: true }); };

    function __vaParseEachTable(table) {
        // Tagged template table support (check before Array.isArray since template objects are Arrays)
        if (table && Array.isArray(table.raw)) {
            var values = Array.prototype.slice.call(arguments, 1);
            var combined = "";
            for (var i = 0; i < table.length; i++) {
                combined += table[i];
                if (i < values.length) combined += JSON.stringify(values[i]);
            }
            var lines = combined.split("\\n").map(function(l) { return l.trim(); }).filter(Boolean);
            if (lines.length < 2) return [];
            var headers = lines[0].split("|").map(function(h) { return h.trim(); });
            var out = [];
            for (var r = 1; r < lines.length; r++) {
                var cells = lines[r].split("|").map(function(c) {
                    var t = c.trim();
                    try { return JSON.parse(t); } catch (_) { return t; }
                });
                var obj = {};
                for (var c = 0; c < headers.length; c++) obj[headers[c]] = cells[c];
                out.push(obj);
            }
            return out;
        }
        if (Array.isArray(table)) return table;
        return [];
    }

    function __vaFormatEachTitle(title, row, idx) {
        var str = String(title);
        if (Array.isArray(row)) {
            var argIdx = 0;
            str = str.replace(/%([sdifoOj%])/g, function(m, spec) {
                if (spec === "%") return "%";
                if (argIdx >= row.length) return m;
                var val = row[argIdx++];
                if (spec === "s") return String(val);
                if (spec === "d" || spec === "i") return String(parseInt(val, 10));
                if (spec === "f") return String(parseFloat(val));
                if (spec === "j" || spec === "o" || spec === "O") return __vaFormatArg(val);
                return m;
            });
            return str;
        }
        if (row && typeof row === "object") {
            str = str.replace(/\\$([A-Za-z_][A-Za-z0-9_]*)/g, function(m, key) {
                return Object.prototype.hasOwnProperty.call(row, key) ? String(row[key]) : m;
            });
            return str;
        }
        return str.replace(/%s/g, String(row)).replace(/%i|%d/g, String(row)).replace(/%#/g, String(idx));
    }

    test.each = function(table) {
        var args = Array.prototype.slice.call(arguments);
        var rows = __vaParseEachTable.apply(undefined, args);
        return function(title, fn) {
            for (var i = 0; i < rows.length; i++) {
                (function(row, idx) {
                    var label = __vaFormatEachTitle(title, row, idx);
                    test(label, function() {
                        if (Array.isArray(row)) return fn.apply(undefined, row);
                        return fn(row);
                    });
                })(rows[i], i);
            }
        };
    };

    var it = test;

    // ---- Asymmetric Matchers ----
    function __vaAsymmetric(kind, checkFn, desc) {
        return { $$typeof: "va.asymmetric", kind: kind, asymmetricMatch: checkFn, description: desc };
    }
    function __vaIsAsymmetric(v) {
        return v !== null && typeof v === "object" && v.$$typeof === "va.asymmetric" && typeof v.asymmetricMatch === "function";
    }

    // ---- Deep Equality & Partial Object Matching ----
    function __vaDeepEqual(a, b, strict) {
        if (__vaIsAsymmetric(b)) return b.asymmetricMatch(a);
        if (__vaIsAsymmetric(a)) return a.asymmetricMatch(b);
        if (Object.is(a, b)) return true;
        if (a === null || b === null || typeof a !== "object" || typeof b !== "object") return false;
        if (a instanceof Date && b instanceof Date) return a.getTime() === b.getTime();
        if (a instanceof RegExp && b instanceof RegExp) return a.source === b.source && a.flags === b.flags;
        if (ArrayBuffer.isView(a) && ArrayBuffer.isView(b)) {
            if (a.byteLength !== b.byteLength) return false;
            var ua = new Uint8Array(a.buffer, a.byteOffset, a.byteLength);
            var ub = new Uint8Array(b.buffer, b.byteOffset, b.byteLength);
            for (var x = 0; x < ua.length; x++) if (ua[x] !== ub[x]) return false;
            return true;
        }
        if (a instanceof Map && b instanceof Map) {
            if (a.size !== b.size) return false;
            var mOk = true;
            a.forEach(function(v, k) { if (!b.has(k) || !__vaDeepEqual(v, b.get(k), strict)) mOk = false; });
            return mOk;
        }
        if (a instanceof Set && b instanceof Set) {
            if (a.size !== b.size) return false;
            var sOk = true;
            a.forEach(function(v) { if (!b.has(v)) sOk = false; });
            return sOk;
        }
        if (Array.isArray(a) !== Array.isArray(b)) return false;
        if (strict && Object.getPrototypeOf(a) !== Object.getPrototypeOf(b)) return false;
        if (Array.isArray(a)) {
            if (a.length !== b.length) return false;
            for (var i = 0; i < a.length; i++) {
                if (!__vaDeepEqual(a[i], b[i], strict)) return false;
            }
            return true;
        }
        var keysA = Object.keys(a).filter(function(k) { return strict || a[k] !== undefined; });
        var keysB = Object.keys(b).filter(function(k) { return strict || b[k] !== undefined; });
        if (keysA.length !== keysB.length) return false;
        for (var j = 0; j < keysA.length; j++) {
            var k = keysA[j];
            if (!Object.prototype.hasOwnProperty.call(b, k) || !__vaDeepEqual(a[k], b[k], strict)) return false;
        }
        return true;
    }

    function __vaMatchObject(actual, subset) {
        if (__vaIsAsymmetric(subset)) return subset.asymmetricMatch(actual);
        if (actual === subset) return true;
        if (actual === null || subset === null || typeof actual !== "object" || typeof subset !== "object") {
            return __vaDeepEqual(actual, subset, false);
        }
        if (actual instanceof Date || subset instanceof Date || actual instanceof RegExp || subset instanceof RegExp) {
            return __vaDeepEqual(actual, subset, false);
        }
        if (Array.isArray(subset)) {
            if (!Array.isArray(actual) || actual.length !== subset.length) return false;
            for (var i = 0; i < subset.length; i++) {
                if (!__vaMatchObject(actual[i], subset[i])) return false;
            }
            return true;
        }
        var keys = Object.keys(subset);
        for (var j = 0; j < keys.length; j++) {
            var k = keys[j];
            if (!(k in actual)) return false;
            if (!__vaMatchObject(actual[k], subset[k])) return false;
        }
        return true;
    }

    function __vaGetProperty(obj, keyPath) {
        var parts = Array.isArray(keyPath) ? keyPath : String(keyPath).split(".");
        var cur = obj;
        for (var i = 0; i < parts.length; i++) {
            if (cur === null || cur === undefined) return { found: false, value: undefined };
            var key = parts[i];
            if (!(key in Object(cur))) return { found: false, value: undefined };
            cur = cur[key];
        }
        return { found: true, value: cur };
    }

    // ---- Expect ----
    function expect(actual) {
        function makeMatchers(negated, promiseMode) {
            function check(cond, msg) {
                var ok = negated ? !cond : cond;
                if (!ok) throw new Error(msg);
            }

            function buildSync(val) {
                return {
                    toBe: function(expected) {
                        check(Object.is(val, expected), "Expected " + __vaFormatArg(val) + (negated ? " not" : "") + " to be " + __vaFormatArg(expected));
                    },
                    toEqual: function(expected) {
                        check(__vaDeepEqual(val, expected, false), "Expected " + __vaFormatArg(val) + (negated ? " not" : "") + " to equal " + __vaFormatArg(expected));
                    },
                    toStrictEqual: function(expected) {
                        check(__vaDeepEqual(val, expected, true), "Expected " + __vaFormatArg(val) + (negated ? " not" : "") + " to strictly equal " + __vaFormatArg(expected));
                    },
                    toBeCloseTo: function(expected, numDigits) {
                        var digits = numDigits !== undefined ? numDigits : 2;
                        var precision = Math.pow(10, -digits) / 2;
                        var diff = Math.abs(val - expected);
                        check(typeof val === "number" && diff < precision, "Expected " + val + " to be close to " + expected + " (precision " + digits + ")");
                    },
                    toMatch: function(pattern) {
                        var re = pattern instanceof RegExp ? pattern : new RegExp(String(pattern));
                        check(typeof val === "string" && re.test(val), "Expected " + __vaFormatArg(val) + (negated ? " not" : "") + " to match " + re);
                    },
                    toMatchObject: function(subset) {
                        check(__vaMatchObject(val, subset), "Expected " + __vaFormatArg(val) + (negated ? " not" : "") + " to match object " + __vaFormatArg(subset));
                    },
                    toContain: function(item) {
                        var found = false;
                        if (typeof val === "string") found = val.indexOf(item) !== -1;
                        else if (Array.isArray(val)) found = val.indexOf(item) !== -1;
                        else if (val instanceof Set) found = val.has(item);
                        check(found, "Expected " + __vaFormatArg(val) + (negated ? " not" : "") + " to contain " + __vaFormatArg(item));
                    },
                    toContainEqual: function(item) {
                        var arr = Array.isArray(val) ? val : (val && val[Symbol.iterator] ? Array.from(val) : []);
                        var found = false;
                        for (var i = 0; i < arr.length; i++) {
                            if (__vaDeepEqual(arr[i], item, false)) { found = true; break; }
                        }
                        check(found, "Expected " + __vaFormatArg(val) + (negated ? " not" : "") + " to contain equal " + __vaFormatArg(item));
                    },
                    toHaveProperty: function(keyPath, expectedVal) {
                        var res = __vaGetProperty(val, keyPath);
                        if (arguments.length >= 2) {
                            check(res.found && __vaDeepEqual(res.value, expectedVal, false), "Expected property '" + keyPath + "' to equal " + __vaFormatArg(expectedVal) + " (got " + __vaFormatArg(res.value) + ")");
                        } else {
                            check(res.found, "Expected object to have property '" + keyPath + "'");
                        }
                    },
                    toBeInstanceOf: function(ctor) {
                        check(val instanceof ctor, "Expected value to be instance of " + (ctor && ctor.name ? ctor.name : String(ctor)));
                    },
                    toBeTruthy: function() {
                        check(Boolean(val), "Expected " + __vaFormatArg(val) + (negated ? " not" : "") + " to be truthy");
                    },
                    toBeFalsy: function() {
                        check(!Boolean(val), "Expected " + __vaFormatArg(val) + (negated ? " not" : "") + " to be falsy");
                    },
                    toBeNull: function() {
                        check(val === null, "Expected " + __vaFormatArg(val) + (negated ? " not" : "") + " to be null");
                    },
                    toBeUndefined: function() {
                        check(val === undefined, "Expected " + __vaFormatArg(val) + (negated ? " not" : "") + " to be undefined");
                    },
                    toBeDefined: function() {
                        check(val !== undefined, "Expected value to be defined");
                    },
                    toBeNaN: function() {
                        check(typeof val === "number" && Number.isNaN(val), "Expected " + __vaFormatArg(val) + " to be NaN");
                    },
                    toBeGreaterThan: function(n) {
                        check(val > n, "Expected " + val + " > " + n);
                    },
                    toBeGreaterThanOrEqual: function(n) {
                        check(val >= n, "Expected " + val + " >= " + n);
                    },
                    toBeLessThan: function(n) {
                        check(val < n, "Expected " + val + " < " + n);
                    },
                    toBeLessThanOrEqual: function(n) {
                        check(val <= n, "Expected " + val + " <= " + n);
                    },
                    toHaveLength: function(n) {
                        var len = val !== null && val !== undefined ? (val.length !== undefined ? val.length : val.size) : undefined;
                        check(len === n, "Expected length " + n + " but got " + len);
                    },
                    toThrow: function(expected) {
                        var threw = false;
                        var caught;
                        if (promiseMode === "rejects") {
                            threw = true;
                            caught = val;
                        } else {
                            try { val(); } catch (e) { threw = true; caught = e; }
                        }
                        if (!expected) {
                            check(threw, negated ? "Expected not to throw" : "Expected to throw");
                            return;
                        }
                        var matches = false;
                        if (threw) {
                            var msg = caught && caught.message ? caught.message : String(caught);
                            if (typeof expected === "string") matches = msg.indexOf(expected) !== -1;
                            else if (expected instanceof RegExp) matches = expected.test(msg);
                            else if (typeof expected === "function") matches = caught instanceof expected;
                        }
                        check(threw && matches, "Expected error to match " + __vaFormatArg(expected) + " (got " + __vaFormatArg(caught) + ")");
                    },
                    toHaveBeenCalled: function() {
                        var calls = val && val.mock ? val.mock.calls : [];
                        check(calls.length > 0, "Expected mock to have been called");
                    },
                    toHaveBeenCalledTimes: function(n) {
                        var calls = val && val.mock ? val.mock.calls : [];
                        check(calls.length === n, "Expected mock to be called " + n + " times, got " + calls.length);
                    },
                    toHaveBeenCalledWith: function() {
                        var expectedArgs = Array.prototype.slice.call(arguments);
                        var calls = val && val.mock ? val.mock.calls : [];
                        var matched = false;
                        for (var i = 0; i < calls.length; i++) {
                            if (__vaDeepEqual(calls[i], expectedArgs, false)) { matched = true; break; }
                        }
                        check(matched, "Expected mock to have been called with " + __vaFormatArg(expectedArgs) + ", calls: " + __vaFormatArg(calls));
                    },
                    toHaveBeenLastCalledWith: function() {
                        var expectedArgs = Array.prototype.slice.call(arguments);
                        var calls = val && val.mock ? val.mock.calls : [];
                        var last = calls.length > 0 ? calls[calls.length - 1] : undefined;
                        check(calls.length > 0 && __vaDeepEqual(last, expectedArgs, false), "Expected last call to be " + __vaFormatArg(expectedArgs) + ", got " + __vaFormatArg(last));
                    },
                    toMatchSnapshot: function() {
                        __vaTestWarning("toMatchSnapshot() is not supported in this runtime (DOM/snapshot tests scheduled post-M8).");
                        throw new Error("toMatchSnapshot() is not supported in VibeArbor JSC runtime (scheduled post-M8)");
                    }
                };
            }

            if (!promiseMode) {
                return buildSync(actual);
            }

            var syncStub = buildSync(undefined);
            var asyncMatchers = {};
            var names = Object.keys(syncStub);
            for (var i = 0; i < names.length; i++) {
                (function(mName) {
                    asyncMatchers[mName] = function() {
                        var mArgs = Array.prototype.slice.call(arguments);
                        return Promise.resolve(actual).then(
                            function(resolved) {
                                if (promiseMode === "rejects") {
                                    throw new Error("Expected promise to reject, but resolved with " + __vaFormatArg(resolved));
                                }
                                return buildSync(resolved)[mName].apply(undefined, mArgs);
                            },
                            function(rejected) {
                                if (promiseMode === "resolves") {
                                    throw new Error("Expected promise to resolve, but rejected with " + __vaFormatArg(rejected));
                                }
                                return buildSync(rejected)[mName].apply(undefined, mArgs);
                            }
                        );
                    };
                })(names[i]);
            }
            return asyncMatchers;
        }

        var root = makeMatchers(false, null);
        root.not = makeMatchers(true, null);
        root.resolves = makeMatchers(false, "resolves");
        root.resolves.not = makeMatchers(true, "resolves");
        root.rejects = makeMatchers(false, "rejects");
        root.rejects.not = makeMatchers(true, "rejects");
        return root;
    }

    expect.any = function(ctor) {
        return __vaAsymmetric("any", function(val) {
            if (ctor === String) return typeof val === "string" || val instanceof String;
            if (ctor === Number) return typeof val === "number" || val instanceof Number;
            if (ctor === Boolean) return typeof val === "boolean" || val instanceof Boolean;
            if (ctor === Function) return typeof val === "function";
            if (ctor === Array) return Array.isArray(val);
            if (ctor === Object) return val !== null && typeof val === "object";
            return val instanceof ctor;
        }, "Any<" + (ctor && ctor.name ? ctor.name : "?") + ">");
    };
    expect.anything = function() {
        return __vaAsymmetric("anything", function(val) { return val !== null && val !== undefined; }, "Anything");
    };
    expect.objectContaining = function(subset) {
        return __vaAsymmetric("objectContaining", function(val) { return __vaMatchObject(val, subset); }, "ObjectContaining");
    };
    expect.arrayContaining = function(expectedArr) {
        return __vaAsymmetric("arrayContaining", function(val) {
            if (!Array.isArray(val)) return false;
            for (var i = 0; i < expectedArr.length; i++) {
                var found = false;
                for (var j = 0; j < val.length; j++) {
                    if (__vaDeepEqual(val[j], expectedArr[i], false)) { found = true; break; }
                }
                if (!found) return false;
            }
            return true;
        }, "ArrayContaining");
    };
    expect.stringContaining = function(sub) {
        return __vaAsymmetric("stringContaining", function(val) {
            return typeof val === "string" && val.indexOf(String(sub)) !== -1;
        }, "StringContaining");
    };
    expect.stringMatching = function(pattern) {
        var re = pattern instanceof RegExp ? pattern : new RegExp(String(pattern));
        return __vaAsymmetric("stringMatching", function(val) {
            return typeof val === "string" && re.test(val);
        }, "StringMatching");
    };

    // ---- Mocks & Spies (`vi`, `jest`, `mock`) ----
    var __vaAllMocks = [];

    function __vaCreateMockFn(defaultImpl) {
        var impl = defaultImpl;
        var onceQueue = [];
        var restoreFn = null;

        function mockFn() {
            var args = Array.prototype.slice.call(arguments);
            mockFn.mock.calls.push(args);
            mockFn.mock.lastCall = args;
            var activeImpl = onceQueue.length > 0 ? onceQueue.shift() : impl;
            try {
                var value = activeImpl ? activeImpl.apply(this, args) : undefined;
                mockFn.mock.results.push({ type: "return", value: value });
                return value;
            } catch (err) {
                mockFn.mock.results.push({ type: "throw", value: err });
                throw err;
            }
        }

        mockFn.mock = { calls: [], results: [], lastCall: undefined };
        mockFn.mockImplementation = function(fn) { impl = fn; return mockFn; };
        mockFn.mockImplementationOnce = function(fn) { onceQueue.push(fn); return mockFn; };
        mockFn.mockReturnValue = function(v) { impl = function() { return v; }; return mockFn; };
        mockFn.mockReturnValueOnce = function(v) { onceQueue.push(function() { return v; }); return mockFn; };
        mockFn.mockResolvedValue = function(v) { impl = function() { return Promise.resolve(v); }; return mockFn; };
        mockFn.mockResolvedValueOnce = function(v) { onceQueue.push(function() { return Promise.resolve(v); }); return mockFn; };
        mockFn.mockRejectedValue = function(err) { impl = function() { return Promise.reject(err); }; return mockFn; };
        mockFn.mockRejectedValueOnce = function(err) { onceQueue.push(function() { return Promise.reject(err); }); return mockFn; };
        mockFn.mockClear = function() {
            mockFn.mock.calls = [];
            mockFn.mock.results = [];
            mockFn.mock.lastCall = undefined;
            return mockFn;
        };
        mockFn.mockReset = function() {
            mockFn.mockClear();
            impl = undefined;
            onceQueue = [];
            return mockFn;
        };
        mockFn.mockRestore = function() {
            mockFn.mockReset();
            if (restoreFn) restoreFn();
            return mockFn;
        };
        mockFn._setRestore = function(fn) { restoreFn = fn; };
        __vaAllMocks.push(mockFn);
        return mockFn;
    }

    function __vaSpyOn(obj, methodName) {
        if (!obj || typeof obj[methodName] !== "function") {
            throw new TypeError("Cannot spy on non-function property '" + String(methodName) + "'");
        }
        var original = obj[methodName];
        var spy = __vaCreateMockFn(function() {
            return original.apply(this, arguments);
        });
        spy._setRestore(function() {
            obj[methodName] = original;
        });
        obj[methodName] = spy;
        return spy;
    }

    function __vaMock(impl) {
        return __vaCreateMockFn(impl);
    }
    __vaMock.module = function(specifier, factory) {
        __vaRegisterModuleMock(String(specifier), factory);
    };
    __vaMock.restore = function() {
        for (var i = 0; i < __vaAllMocks.length; i++) __vaAllMocks[i].mockRestore();
        __vaClearModuleMocks();
    };

    var vi = {
        fn: __vaCreateMockFn,
        spyOn: __vaSpyOn,
        mock: function(specifier, factory) { __vaRegisterModuleMock(String(specifier), factory); },
        clearAllMocks: function() { for (var i = 0; i < __vaAllMocks.length; i++) __vaAllMocks[i].mockClear(); },
        resetAllMocks: function() { for (var i = 0; i < __vaAllMocks.length; i++) __vaAllMocks[i].mockReset(); },
        restoreAllMocks: function() { for (var i = 0; i < __vaAllMocks.length; i++) __vaAllMocks[i].mockRestore(); }
    };
    var jest = vi;

    // ---- Execution Plan Builder & Async Step Driver ----
    var __vaPlan = [];
    var __vaStepState = { settled: true, error: null };

    function __vaHasAnyOnly(suite) {
        if (suite.only) return true;
        for (var t = 0; t < suite.tests.length; t++) {
            if (suite.tests[t].only) return true;
        }
        for (var c = 0; c < suite.children.length; c++) {
            if (__vaHasAnyOnly(suite.children[c])) return true;
        }
        return false;
    }

    function __vaBuildExecutionPlan(pattern) {
        __vaPlan = [];
        var hasOnly = __vaHasAnyOnly(__vaRootSuite);
        var re = null;
        if (pattern && String(pattern).length > 0) {
            try { re = new RegExp(String(pattern)); } catch (_) { re = null; }
        }

        function matchesPattern(label) {
            if (!pattern || String(pattern).length === 0) return true;
            if (re && re.test(label)) return true;
            return label.indexOf(String(pattern)) !== -1;
        }

        function hasRunnableTests(suite, ancestorOnly) {
            if (suite.skip) return false;
            var suiteOnly = ancestorOnly || suite.only;
            for (var t = 0; t < suite.tests.length; t++) {
                var tc = suite.tests[t];
                var label = suite.fullName ? (suite.fullName + " > " + tc.name) : tc.name;
                if (!matchesPattern(label)) continue;
                var skipped = tc.skip || (hasOnly && !(suiteOnly || tc.only));
                if (!skipped) return true;
            }
            for (var c = 0; c < suite.children.length; c++) {
                if (hasRunnableTests(suite.children[c], suiteOnly)) return true;
            }
            return false;
        }

        function visitSuite(suite, ancestorBeforeEach, ancestorAfterEach, ancestorOnly) {
            var suiteOnly = ancestorOnly || suite.only;
            var mergedBeforeEach = ancestorBeforeEach.concat(suite.beforeEach);
            var mergedAfterEach = suite.afterEach.concat(ancestorAfterEach);
            var suiteHasRunnable = hasRunnableTests(suite, ancestorOnly);

            // Determine if any descendant tests will actually run (not skipped / filtered out)
            var suiteSteps = [];
            for (var t = 0; t < suite.tests.length; t++) {
                var tc = suite.tests[t];
                var label = suite.fullName ? (suite.fullName + " > " + tc.name) : tc.name;
                if (!matchesPattern(label)) continue;
                var skipped = tc.skip || (hasOnly && !(suiteOnly || tc.only));
                suiteSteps.push({
                    kind: "test",
                    label: label,
                    skipped: skipped,
                    fn: tc.fn,
                    beforeEach: mergedBeforeEach.slice(),
                    afterEach: mergedAfterEach.slice()
                });
            }

            if (suiteHasRunnable) {
                for (var ba = 0; ba < suite.beforeAll.length; ba++) {
                    __vaPlan.push({
                        index: __vaPlan.length,
                        kind: "beforeAll",
                        label: suite.fullName || "root",
                        skipped: false,
                        fn: suite.beforeAll[ba]
                    });
                }
            }

            for (var s = 0; s < suiteSteps.length; s++) {
                var st = suiteSteps[s];
                st.index = __vaPlan.length;
                __vaPlan.push(st);
            }

            for (var c = 0; c < suite.children.length; c++) {
                visitSuite(suite.children[c], mergedBeforeEach, mergedAfterEach, suiteOnly);
            }

            if (suiteHasRunnable) {
                for (var aa = 0; aa < suite.afterAll.length; aa++) {
                    __vaPlan.push({
                        index: __vaPlan.length,
                        kind: "afterAll",
                        label: suite.fullName || "root",
                        skipped: false,
                        fn: suite.afterAll[aa]
                    });
                }
            }
        }

        visitSuite(__vaRootSuite, [], [], false);
        return __vaPlan.map(function(p) {
            return { index: p.index, kind: p.kind, label: p.label, skipped: p.skipped };
        });
    }

    function __vaFormatError(err) {
        if (!err) return "Unknown error";
        if (typeof err === "string") return err;
        if (err.message) return err.message;
        return String(err);
    }

    function __vaStartPlanStep(idx) {
        var step = __vaPlan[idx];
        __vaStepState = { settled: false, error: null };

        function runChain(fns, pos) {
            if (pos >= fns.length) return Promise.resolve();
            return Promise.resolve().then(function() { return fns[pos](); }).then(function() {
                return runChain(fns, pos + 1);
            });
        }

        var p;
        if (step.kind === "test") {
            var capturedError = null;
            p = runChain(step.beforeEach, 0)
                .then(function() { return step.fn(); })
                .then(
                    function() { return runChain(step.afterEach, 0); },
                    function(err) {
                        capturedError = err;
                        return runChain(step.afterEach, 0).then(
                            function() { throw capturedError; },
                            function() { throw capturedError; }
                        );
                    }
                );
        } else {
            p = Promise.resolve().then(function() { return step.fn(); });
        }

        p.then(
            function() {
                __vaStepState = { settled: true, error: null };
            },
            function(err) {
                __vaStepState = { settled: true, error: __vaFormatError(err) };
            }
        );
    }

    function __vaGetStepState() {
        return __vaStepState;
    }

    var __vaBunTestModule = {
        describe: describe,
        test: test,
        it: it,
        expect: expect,
        beforeAll: beforeAll,
        afterAll: afterAll,
        beforeEach: beforeEach,
        afterEach: afterEach,
        mock: __vaMock,
        spyOn: __vaSpyOn,
        vi: vi,
        jest: jest
    };

    var __vaVitestModule = {
        describe: describe,
        test: test,
        it: it,
        expect: expect,
        beforeAll: beforeAll,
        afterAll: afterAll,
        beforeEach: beforeEach,
        afterEach: afterEach,
        vi: vi
    };

    var __vaNodeTestMock = (function() {
        var m = {
            fn: function(impl) { return __vaMock(impl); },
            method: function(obj, prop) { return __vaSpyOn(obj, prop); },
            reset: function() {
                for (var i = 0; i < __vaActiveSpies.length; i++) {
                    __vaActiveSpies[i].mockReset();
                }
            },
            restoreAll: function() {
                for (var i = 0; i < __vaActiveSpies.length; i++) {
                    __vaActiveSpies[i].mockRestore();
                }
            }
        };
        return m;
    })();

    var __vaNodeTestModule = (function() {
        function nodeTest(name, optsOrFn, fn) {
            if (typeof optsOrFn === "object" && optsOrFn !== null && typeof fn === "function") {
                if (optsOrFn.skip) return test.skip(name, fn);
                if (optsOrFn.only) return test.only(name, fn);
                return test(name, fn);
            }
            return test(name, optsOrFn);
        }
        nodeTest.describe = describe;
        nodeTest.suite = describe;
        nodeTest.it = it;
        nodeTest.test = nodeTest;
        nodeTest.skip = test.skip;
        nodeTest.only = test.only;
        nodeTest.before = beforeAll;
        nodeTest.after = afterAll;
        nodeTest.beforeEach = beforeEach;
        nodeTest.afterEach = afterEach;
        nodeTest.mock = __vaNodeTestMock;
        nodeTest.default = nodeTest;
        return nodeTest;
    })();
    """
}
