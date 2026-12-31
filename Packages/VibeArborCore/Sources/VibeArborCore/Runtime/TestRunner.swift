import Foundation
import JavaScriptCore
import VibeArborContracts

/// Options parsed for `bun test`, `vitest`, and `jest` runs.
public struct TestRunOptions: Sendable {
    public var targets: [String] = []
    public var bail: Bool = false
    public var timeoutMs: Int? = nil
    public var testNamePattern: String? = nil
    public var preloadFiles: [String] = []
    public var runInBand: Bool = false
    public var maxWorkers: Int? = nil
    public var environment: String? = nil
    public var configPath: String? = nil
    public var updateSnapshots: Bool = false
    public var passWithNoTests: Bool = false
    public var reporter: TestReporterKind = .default

    public init() {}
}

/// Unified `bun:test`, `vitest`, `jest`, and `node:test` runner executing test files across
/// isolated `JSSession` + `JSVirtualMachine` workers with AST mock hoisting, DOM shims,
/// `.snap` v1 snapshots, fake timers, and multiple reporters.
final class TestRunner {
    private unowned let session: JSSession
    var activeFilePath: String?
    var snapshotStore: SnapshotStore?
    var updateSnapshots: Bool = false
    private var currentTestFullName: String = ""
    private var snapshotKeyCounters: [String: Int] = [:]
    private var inlineSnapshotCallIndex: Int = 0
    private var hasSkippedOrFilteredTests: Bool = false

    init(session: JSSession) {
        self.session = session
    }

    @discardableResult
    static func installStub(
        on context: JSContext,
        session: JSSession,
        snapshotStore: SnapshotStore? = nil,
        updateSnapshots: Bool = false
    ) -> TestRunner {
        if let existing = session.testRunnerBridge {
            if let snapshotStore {
                existing.snapshotStore = snapshotStore
            }
            existing.updateSnapshots = updateSnapshots
            return existing
        }
        let runner = TestRunner(session: session)
        runner.snapshotStore = snapshotStore
        runner.updateSnapshots = updateSnapshots
        session.testRunnerBridge = runner
        runner.install(on: context)
        return runner
    }

    func install(on context: JSContext) {
        if context.objectForKeyedSubscript("__vibearborTestRuntime")?.isUndefined ?? true {
            if let runtimeScript = ToolingAssetsLocator.shared.loadScript(
                named: "test-runtime.js",
                environment: session.env
            ) {
                _ = context.evaluateScript(runtimeScript)
            }
        }

        let registerMockModule: @convention(block) (String, JSValue) -> Void = { [weak self] specifier, factory in
            guard let self else { return }
            let fromFile = self.activeFilePath
                ?? self.session.moduleLoader?.currentEntrypointPath
                ?? (self.session.cwd as NSString).appendingPathComponent("index.ts")
            self.session.moduleLoader?.registerModuleMock(specifier: specifier, fromFile: fromFile, factory: factory)
        }

        let registerResolvedMockModule: @convention(block) (String, JSValue) -> Void = { [weak self] specifier, exports in
            guard let self else { return }
            let fromFile = self.activeFilePath
                ?? self.session.moduleLoader?.currentEntrypointPath
                ?? (self.session.cwd as NSString).appendingPathComponent("index.ts")
            self.session.moduleLoader?.registerResolvedModuleMock(specifier: specifier, fromFile: fromFile, exports: exports)
        }

        let unregisterMockModule: @convention(block) (String) -> Void = { [weak self] specifier in
            guard let self else { return }
            let fromFile = self.activeFilePath
                ?? self.session.moduleLoader?.currentEntrypointPath
                ?? (self.session.cwd as NSString).appendingPathComponent("index.ts")
            self.session.moduleLoader?.unregisterModuleMock(specifier: specifier, fromFile: fromFile)
        }

        let resetModules: @convention(block) () -> Void = { [weak self] in
            self?.session.moduleLoader?.resetModules()
        }

        let importActualHook: @convention(block) (String) -> JSValue = { [weak self] specifier in
            guard let self, let ctx = self.session.context else { return JSValue() }
            let fromFile = self.activeFilePath
                ?? self.session.moduleLoader?.currentEntrypointPath
                ?? (self.session.cwd as NSString).appendingPathComponent("index.ts")
            return self.session.moduleLoader?.importActual(specifier: specifier, fromFile: fromFile) ?? JSValue(undefinedIn: ctx)
        }

        let importMockHook: @convention(block) (String) -> JSValue = { [weak self] specifier in
            guard let self, let ctx = self.session.context else { return JSValue() }
            let fromFile = self.activeFilePath
                ?? self.session.moduleLoader?.currentEntrypointPath
                ?? (self.session.cwd as NSString).appendingPathComponent("index.ts")
            return self.session.moduleLoader?.importMock(specifier: specifier, fromFile: fromFile) ?? JSValue(undefinedIn: ctx)
        }

        let clearMockModules: @convention(block) () -> Void = { [weak self] in
            self?.session.moduleLoader?.clearModuleMocks()
        }

        let warnUnsupported: @convention(block) (String) -> Void = { [weak self] msg in
            self?.session.appendStderr("Warning: \(msg)\n")
        }

        let matchSnapshotHook: @convention(block) (String, String, Bool, JSValue, JSValue) -> JSValue = {
            [weak self] hint, actualFormatted, isInline, expectedInlineVal, testNameVal in
            guard let self, let ctx = self.session.context else { return JSValue() }
            let testFile = self.activeFilePath
                ?? self.session.moduleLoader?.currentEntrypointPath
                ?? (self.session.cwd as NSString).appendingPathComponent("unknown.test.ts")
            let store = self.snapshotStore ?? SnapshotStore(sandbox: self.session.sandbox, cwd: self.session.cwd)

            let outcome: SnapshotMatchOutcome
            if isInline {
                let expectedStr: String? = (!expectedInlineVal.isUndefined && !expectedInlineVal.isNull)
                    ? expectedInlineVal.toString()
                    : nil
                let idx = self.inlineSnapshotCallIndex
                self.inlineSnapshotCallIndex += 1
                outcome = store.matchInlineSnapshot(
                    testFile: testFile,
                    actualFormatted: actualFormatted,
                    expectedInline: expectedStr,
                    callIndex: idx,
                    updateSnapshots: self.updateSnapshots,
                    allowInlineRewrite: !self.hasSkippedOrFilteredTests
                )
            } else {
                let explicitTestName: String? = (!testNameVal.isUndefined && !testNameVal.isNull)
                    ? testNameVal.toString()
                    : nil
                let baseName: String
                if let explicitTestName, !explicitTestName.isEmpty {
                    baseName = explicitTestName
                } else if !self.currentTestFullName.isEmpty {
                    baseName = self.currentTestFullName
                } else {
                    baseName = "snapshot"
                }
                let keyPrefix = hint.isEmpty ? baseName : "\(baseName): \(hint)"
                let count = (self.snapshotKeyCounters[keyPrefix] ?? 0) + 1
                self.snapshotKeyCounters[keyPrefix] = count
                let fullKey = "\(keyPrefix) \(count)"
                outcome = store.matchSnapshot(
                    testFile: testFile,
                    key: fullKey,
                    actualFormatted: actualFormatted,
                    updateSnapshots: self.updateSnapshots
                )
            }

            let res = JSValue(newObjectIn: ctx)
            switch outcome {
            case .matched, .created, .updated:
                res?.setObject(true, forKeyedSubscript: "ok" as NSString)
            case let .mismatched(expected, actual):
                res?.setObject(false, forKeyedSubscript: "ok" as NSString)
                res?.setObject("Snapshot mismatch:\nExpected:\n\(expected)\n\nReceived:\n\(actual)", forKeyedSubscript: "error" as NSString)
            case let .error(msg):
                res?.setObject(false, forKeyedSubscript: "ok" as NSString)
                res?.setObject(msg, forKeyedSubscript: "error" as NSString)
            }
            return res ?? JSValue(undefinedIn: ctx)
        }

        let matchFileSnapshotHook: @convention(block) (String, String) -> JSValue = {
            [weak self] relativeFilePath, actualContent in
            guard let self, let ctx = self.session.context else { return JSValue() }
            let testFile = self.activeFilePath
                ?? self.session.moduleLoader?.currentEntrypointPath
                ?? (self.session.cwd as NSString).appendingPathComponent("unknown.test.ts")
            let store = self.snapshotStore ?? SnapshotStore(sandbox: self.session.sandbox, cwd: self.session.cwd)
            let outcome = store.matchFileSnapshot(
                testFile: testFile,
                relativeFilePath: relativeFilePath,
                actualContent: actualContent,
                updateSnapshots: self.updateSnapshots
            )
            let res = JSValue(newObjectIn: ctx)
            switch outcome {
            case .matched, .created, .updated:
                res?.setObject(true, forKeyedSubscript: "ok" as NSString)
            case let .mismatched(expected, actual):
                res?.setObject(false, forKeyedSubscript: "ok" as NSString)
                res?.setObject("File snapshot mismatch:\nExpected:\n\(expected)\n\nReceived:\n\(actual)", forKeyedSubscript: "error" as NSString)
            case let .error(msg):
                res?.setObject(false, forKeyedSubscript: "ok" as NSString)
                res?.setObject(msg, forKeyedSubscript: "error" as NSString)
            }
            return res ?? JSValue(undefinedIn: ctx)
        }

        let setActiveTestName: @convention(block) (String) -> Void = { [weak self] name in
            self?.currentTestFullName = name
        }

        context.setObject(registerMockModule, forKeyedSubscript: "__vaRegisterModuleMock" as NSString)
        context.setObject(registerResolvedMockModule, forKeyedSubscript: "__vaRegisterResolvedModuleMock" as NSString)
        context.setObject(unregisterMockModule, forKeyedSubscript: "__vaUnregisterModuleMock" as NSString)
        context.setObject(resetModules, forKeyedSubscript: "__vaResetModules" as NSString)
        context.setObject(importActualHook, forKeyedSubscript: "__vaImportActual" as NSString)
        context.setObject(importMockHook, forKeyedSubscript: "__vaImportMock" as NSString)
        context.setObject(clearMockModules, forKeyedSubscript: "__vaClearModuleMocks" as NSString)
        context.setObject(warnUnsupported, forKeyedSubscript: "__vaTestWarning" as NSString)
        context.setObject(matchSnapshotHook, forKeyedSubscript: "__vaMatchSnapshot" as NSString)
        context.setObject(matchFileSnapshotHook, forKeyedSubscript: "__vaMatchFileSnapshot" as NSString)
        context.setObject(setActiveTestName, forKeyedSubscript: "__vaSetActiveTestName" as NSString)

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
        if specifier == "@jest/globals" {
            return context.objectForKeyedSubscript("__vaJestGlobalsModule")
        }
        return context.objectForKeyedSubscript("__vaBunTestModule")
    }

    // MARK: - CLI Option Parsing

    static func parseOptions(from args: [String], preloads: [String] = []) -> TestRunOptions {
        var opts = TestRunOptions()
        opts.preloadFiles = preloads
        var i = 0
        while i < args.count {
            let arg = args[i]
            if (arg == "run" || arg == "--run") && opts.targets.isEmpty {
                i += 1
                continue
            }
            if arg == "--run" {
                i += 1
                continue
            }
            if arg == "--bail" || arg == "-b" {
                opts.bail = true
            } else if arg == "--runInBand" || arg == "--run-in-band" || arg == "-i" || arg == "--no-file-parallelism" {
                opts.runInBand = true
            } else if arg == "-u" || arg == "--updateSnapshot" || arg == "--update-snapshots" {
                opts.updateSnapshots = true
            } else if arg == "--passWithNoTests" || arg == "--pass-with-no-tests" {
                opts.passWithNoTests = true
            } else if (arg == "--timeout" || arg == "--testTimeout"), i + 1 < args.count {
                if let ms = Int(args[i + 1]), ms > 0 { opts.timeoutMs = ms }
                i += 2
                continue
            } else if arg.hasPrefix("--timeout=") {
                let raw = String(arg.dropFirst("--timeout=".count))
                if let ms = Int(raw), ms > 0 { opts.timeoutMs = ms }
            } else if arg.hasPrefix("--testTimeout=") {
                let raw = String(arg.dropFirst("--testTimeout=".count))
                if let ms = Int(raw), ms > 0 { opts.timeoutMs = ms }
            } else if (arg == "-t" || arg == "--test-name-pattern" || arg == "--testNamePattern"), i + 1 < args.count {
                opts.testNamePattern = args[i + 1]
                i += 2
                continue
            } else if arg.hasPrefix("--test-name-pattern=") {
                opts.testNamePattern = String(arg.dropFirst("--test-name-pattern=".count))
            } else if arg.hasPrefix("--testNamePattern=") {
                opts.testNamePattern = String(arg.dropFirst("--testNamePattern=".count))
            } else if arg.hasPrefix("-t=") {
                opts.testNamePattern = String(arg.dropFirst("-t=".count))
            } else if (arg == "--environment" || arg == "--testEnvironment"), i + 1 < args.count {
                opts.environment = TestConfigLoader.normalizeEnvironmentName(args[i + 1])
                i += 2
                continue
            } else if arg.hasPrefix("--environment=") {
                opts.environment = TestConfigLoader.normalizeEnvironmentName(String(arg.dropFirst("--environment=".count)))
            } else if arg.hasPrefix("--testEnvironment=") {
                opts.environment = TestConfigLoader.normalizeEnvironmentName(String(arg.dropFirst("--testEnvironment=".count)))
            } else if (arg == "--config" || arg == "-c"), i + 1 < args.count {
                opts.configPath = args[i + 1]
                i += 2
                continue
            } else if arg.hasPrefix("--config=") {
                opts.configPath = String(arg.dropFirst("--config=".count))
            } else if (arg == "--reporter" || arg == "--reporters"), i + 1 < args.count {
                opts.reporter = TestReporterKind(rawOption: args[i + 1])
                i += 2
                continue
            } else if arg.hasPrefix("--reporter=") {
                opts.reporter = TestReporterKind(rawOption: String(arg.dropFirst("--reporter=".count)))
            } else if arg.hasPrefix("--reporters=") {
                opts.reporter = TestReporterKind(rawOption: String(arg.dropFirst("--reporters=".count)))
            } else if (arg == "--maxWorkers" || arg == "--max-workers" || arg == "-w"), i + 1 < args.count {
                opts.maxWorkers = parseMaxWorkersValue(args[i + 1])
                i += 2
                continue
            } else if arg.hasPrefix("--maxWorkers=") {
                opts.maxWorkers = parseMaxWorkersValue(String(arg.dropFirst("--maxWorkers=".count)))
            } else if arg.hasPrefix("--max-workers=") {
                opts.maxWorkers = parseMaxWorkersValue(String(arg.dropFirst("--max-workers=".count)))
            } else if !arg.hasPrefix("-") {
                opts.targets.append(arg)
            }
            i += 1
        }
        return opts
    }

    private static func parseMaxWorkersValue(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("%"), let pct = Int(trimmed.dropLast()), pct > 0 {
            let cores = ProcessInfo.processInfo.activeProcessorCount
            return max(1, (cores * pct) / 100)
        }
        if let n = Int(trimmed), n > 0 {
            return n
        }
        return nil
    }

    // MARK: - Execution

    static func runTests(
        options: TestRunOptions,
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        urlSession: URLSession,
        moduleCompiler: any JSModuleCompiling,
        wasmEngine: any WebAssemblyEngineProviding = NoOpWebAssemblyEngine(),
        invokedTool: String = "bun",
        stripTypesEnabled: Bool = true,
        resolveConditions: [String]? = nil,
        cancelCheck: (@Sendable () -> Bool)? = nil,
        onStreamOutput: (@Sendable (String) -> Void)? = nil
    ) -> JSExecutionResult {
        let runStartNs = DispatchTime.now().uptimeNanoseconds

        let projectConfig: TestProjectConfig
        switch TestConfigLoader.loadConfig(
            cwd: cwd,
            explicitConfigPath: options.configPath,
            env: env,
            sandbox: sandbox,
            urlSession: urlSession,
            moduleCompiler: moduleCompiler,
            invokedTool: invokedTool
        ) {
        case let .success(cfg):
            projectConfig = cfg
        case let .failure(err):
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
        }

        let files: [String]
        switch discoverTestFiles(
            targets: options.targets,
            cwd: cwd,
            sandbox: sandbox,
            searchBaseDir: projectConfig.rootDir ?? cwd,
            includeGlobs: projectConfig.include,
            excludeGlobs: projectConfig.exclude,
            testRegexes: projectConfig.testRegex
        ) {
        case let .success(found):
            files = found
        case let .failure(err):
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "\(err.localizedDescription)\n")
        }

        if files.isEmpty {
            if options.passWithNoTests {
                let emptyReport = TestRunReport(files: [], totalDurationMs: 0)
                if options.reporter == .json || options.reporter == .junit || options.reporter == .tap {
                    let rendered = TestReporter.render(report: emptyReport, kind: options.reporter, cwd: cwd)
                    return JSExecutionResult(exitCode: 0, stdout: rendered.stdout, stderr: rendered.stderr)
                }
                return JSExecutionResult(
                    exitCode: 0,
                    stdout: "No test files found, exiting with code 0 (--passWithNoTests)\n",
                    stderr: ""
                )
            }
            return JSExecutionResult(exitCode: 1, stdout: "", stderr: "error: no test files found\n")
        }

        let effectiveTimeoutMs = options.timeoutMs ?? projectConfig.testTimeoutMs ?? 5_000
        let testTimeoutSec = max(0.05, Double(effectiveTimeoutMs) / 1000.0)
        let snapshotStore = SnapshotStore(sandbox: sandbox, cwd: cwd)
        let workerCount = TestWorkerPool.recommendedWorkerCount(
            fileCount: files.count,
            requestedMaxWorkers: options.maxWorkers,
            runInBand: options.runInBand
        )
        let allPreloads = options.preloadFiles + projectConfig.setupFiles

        let shouldStream = onStreamOutput != nil && (options.reporter == .default || options.reporter == .verbose || options.reporter == .dot)
        if shouldStream, let onStreamOutput {
            let header = TestReporter.renderStreamHeader(tool: invokedTool, cwd: cwd)
            if !header.isEmpty {
                onStreamOutput(header)
            }
        }

        let onFileCompleted: (@Sendable (TestFileReport) -> Void)?
        if shouldStream, let onStreamOutput {
            let reporterKind = options.reporter
            onFileCompleted = { report in
                let chunk = TestReporter.renderStreamFile(report, tool: invokedTool, kind: reporterKind, cwd: cwd)
                if !chunk.isEmpty {
                    onStreamOutput(chunk)
                }
            }
        } else {
            onFileCompleted = nil
        }

        let (fileReports, cancelled) = TestWorkerPool.execute(
            files: files,
            workerCount: workerCount,
            bail: options.bail,
            cancelCheck: cancelCheck,
            onFileCompleted: onFileCompleted
        ) { file, workerIndex, virtualMachine in
            executeSingleTestFile(
                file: file,
                workerIndex: workerIndex,
                virtualMachine: virtualMachine,
                options: options,
                projectConfig: projectConfig,
                allPreloads: allPreloads,
                testTimeoutMs: effectiveTimeoutMs,
                testTimeoutSec: testTimeoutSec,
                snapshotStore: snapshotStore,
                cwd: cwd,
                env: env,
                sandbox: sandbox,
                urlSession: urlSession,
                moduleCompiler: moduleCompiler,
                wasmEngine: wasmEngine,
                invokedTool: invokedTool,
                stripTypesEnabled: stripTypesEnabled,
                resolveConditions: resolveConditions,
                suppressPerCaseOutput: shouldStream,
                cancelCheck: cancelCheck
            )
        }

        let totalDurationMs = Double(DispatchTime.now().uptimeNanoseconds &- runStartNs) / 1_000_000.0
        let runReport = TestRunReport(
            files: fileReports,
            totalDurationMs: totalDurationMs,
            snapshotSummary: snapshotStore.currentSummary(),
            cancelled: cancelled
        )

        if shouldStream, let onStreamOutput {
            let summaryChunk = TestReporter.renderStreamSummary(
                report: runReport,
                tool: invokedTool,
                kind: options.reporter
            )
            if !summaryChunk.isEmpty {
                onStreamOutput(summaryChunk)
            }
            if cancelled {
                return JSExecutionResult(exitCode: 130, stdout: "", stderr: "")
            }
            return JSExecutionResult(
                exitCode: runReport.totalFail > 0 ? 1 : 0,
                stdout: "",
                stderr: ""
            )
        }

        var rendered = TestReporter.render(report: runReport, kind: options.reporter, cwd: cwd)
        if cancelled {
            rendered.stderr += "Test run cancelled.\n"
            return JSExecutionResult(exitCode: 130, stdout: rendered.stdout, stderr: rendered.stderr)
        }

        return JSExecutionResult(
            exitCode: runReport.totalFail > 0 ? 1 : 0,
            stdout: rendered.stdout,
            stderr: rendered.stderr
        )
    }

    private static func executeSingleTestFile(
        file: String,
        workerIndex: Int,
        virtualMachine: JSVirtualMachine,
        options: TestRunOptions,
        projectConfig: TestProjectConfig,
        allPreloads: [String],
        testTimeoutMs: Int,
        testTimeoutSec: TimeInterval,
        snapshotStore: SnapshotStore,
        cwd: String,
        env: [String: String],
        sandbox: SandboxPolicy,
        urlSession: URLSession,
        moduleCompiler: any JSModuleCompiling,
        wasmEngine: any WebAssemblyEngineProviding = NoOpWebAssemblyEngine(),
        invokedTool: String,
        stripTypesEnabled: Bool,
        resolveConditions: [String]?,
        suppressPerCaseOutput: Bool = false,
        cancelCheck: (@Sendable () -> Bool)?
    ) -> TestFileReport {
        let fileStartNs = DispatchTime.now().uptimeNanoseconds
        var sessionEnv = projectConfig.env
        for (k, v) in env {
            sessionEnv[k] = v
        }
        guard let session = JSSession(
            cwd: cwd,
            argv: [invokedTool, "test", file],
            env: sessionEnv,
            sandbox: sandbox,
            urlSession: urlSession,
            moduleCompiler: moduleCompiler,
            wasmEngine: wasmEngine,
            virtualMachine: virtualMachine,
            invokedTool: invokedTool,
            stripTypesEnabled: stripTypesEnabled,
            resolveConditions: resolveConditions
        ) else {
            return TestFileReport(
                filePath: file,
                passCount: 0,
                failCount: 1,
                skipCount: 0,
                durationMs: 0,
                stdout: "",
                stderr: "error: failed to create runtime context for '\(file)'\n",
                cases: [],
                fileError: "failed to create runtime context",
                workerIndex: workerIndex
            )
        }

        session.testAliases = projectConfig.alias

        defer {
            session.eventLoop.performSync {
                if let ctx = session.context {
                    _ = ctx.evaluateScript("""
                    try { if (typeof vi !== "undefined" && typeof vi.useRealTimers === "function") vi.useRealTimers(); } catch (_) {}
                    try { if (globalThis.__vibearborDOMEnv && typeof globalThis.__vibearborDOMEnv.teardown === "function") globalThis.__vibearborDOMEnv.teardown(); } catch (_) {}
                    """)
                    JSGarbageCollect(ctx.jsGlobalContextRef)
                }
            }
            session.closeAll()
        }

        guard let runner = session.eventLoop.performSync({
            TestRunner.installStub(
                on: session.context,
                session: session,
                snapshotStore: snapshotStore,
                updateSnapshots: options.updateSnapshots
            )
        }) else {
            return TestFileReport(
                filePath: file,
                passCount: 0,
                failCount: 1,
                skipCount: 0,
                durationMs: 0,
                stdout: "",
                stderr: "error: event loop stopped while initializing runner for '\(file)'\n",
                cases: [],
                fileError: "event loop stopped",
                workerIndex: workerIndex
            )
        }

        // Resolve effective test environment: docblock > CLI flag > config > "node"
        let docblockEnv = TestConfigLoader.parseEnvironmentDocblock(inFileAt: file)
        let effectiveEnv = docblockEnv ?? options.environment ?? projectConfig.environment ?? "node"
        if effectiveEnv == "linkedom" || effectiveEnv == "happy-dom" || effectiveEnv == "jsdom" {
            let domOptsLiteral = projectConfig.domURL.map { "{ url: \(Self.jsonLiteral($0)) }" } ?? "undefined"
            let domInstalled: String? = session.eventLoop.performSync { () -> String? in
                guard let ctx = session.context else { return "runtime context missing" }
                session.lastError = nil
                _ = ctx.evaluateScript("if (globalThis.__vibearborTestRuntime && typeof globalThis.__vibearborTestRuntime.installDOMEnvironment === 'function') { globalThis.__vibearborTestRuntime.installDOMEnvironment(\(Self.jsonLiteral(effectiveEnv)), \(domOptsLiteral)); }")
                return session.lastError
            } ?? nil
            if let domErr = domInstalled {
                let snap = session.snapshotOutput()
                let dur = Double(DispatchTime.now().uptimeNanoseconds &- fileStartNs) / 1_000_000.0
                return TestFileReport(
                    filePath: file,
                    passCount: 0,
                    failCount: 1,
                    skipCount: 0,
                    durationMs: dur,
                    stdout: snap.stdout,
                    stderr: snap.stderr + "✗ \(file): DOM environment setup failed: \(domErr)\n",
                    cases: [],
                    fileError: domErr,
                    workerIndex: workerIndex
                )
            }
            session.isDOMEnvironmentActive = true
            session.activeDOMKind = effectiveEnv
        }

        // Load preload / setupFiles
        for preload in allPreloads {
            _ = session.eventLoop.performSync {
                if case let .success(safePreload) = session.sandbox.resolvePath(preload, relativeTo: cwd) {
                    runner.activeFilePath = safePreload
                }
                session.moduleLoader?.loadEntry(filePath: preload)
            }
            if let loadErr = session.lastError {
                let snap = session.snapshotOutput()
                let dur = Double(DispatchTime.now().uptimeNanoseconds &- fileStartNs) / 1_000_000.0
                return TestFileReport(
                    filePath: file,
                    passCount: 0,
                    failCount: 1,
                    skipCount: 0,
                    durationMs: dur,
                    stdout: snap.stdout,
                    stderr: snap.stderr + "✗ preload '\(preload)': \(loadErr)\n",
                    cases: [],
                    fileError: "preload '\(preload)': \(loadErr)",
                    workerIndex: workerIndex
                )
            }
        }

        // Load test file through ModuleLoader
        _ = session.eventLoop.performSync {
            runner.activeFilePath = file
            session.moduleLoader?.loadEntry(filePath: file)
        }

        // Drain any top-level await in test file before building plan
        if session.lastError == nil {
            _ = session.drainUntilIdle(timeout: testTimeoutSec, cancelCheck: cancelCheck)
        }

        if let loadErr = session.lastError {
            let snap = session.snapshotOutput()
            let dur = Double(DispatchTime.now().uptimeNanoseconds &- fileStartNs) / 1_000_000.0
            return TestFileReport(
                filePath: file,
                passCount: 0,
                failCount: 1,
                skipCount: 0,
                durationMs: dur,
                stdout: snap.stdout,
                stderr: snap.stderr + "✗ \(file): \(loadErr)\n",
                cases: [],
                fileError: loadErr,
                workerIndex: workerIndex
            )
        }
        if let exitCode = session.exitCode, exitCode != 0 {
            let snap = session.snapshotOutput()
            let dur = Double(DispatchTime.now().uptimeNanoseconds &- fileStartNs) / 1_000_000.0
            let msg = snap.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let errText = msg.isEmpty ? "Module evaluation failed with exit code \(exitCode)" : msg
            return TestFileReport(
                filePath: file,
                passCount: 0,
                failCount: 1,
                skipCount: 0,
                durationMs: dur,
                stdout: snap.stdout,
                stderr: snap.stderr,
                cases: [],
                fileError: errText,
                workerIndex: workerIndex
            )
        }

        let plan = runner.preparePlan(pattern: options.testNamePattern)
        runner.hasSkippedOrFilteredTests = session.eventLoop.performSync {
            session.context.objectForKeyedSubscript("__vaHasSkippedOrFilteredTests")?.call(withArguments: [])?.toBool() ?? false
        } ?? false
        var fPass = 0
        var fFail = 0
        var fSkip = 0
        var cases: [TestCaseReport] = []

        var planCursor = 0
        while planCursor < plan.count {
            if cancelCheck?() == true {
                break
            }
            if options.bail && fFail > 0 {
                break
            }

            let step = plan[planCursor]
            if step.skipped {
                fSkip += 1
                if !suppressPerCaseOutput {
                    session.appendStdout("○ \(step.label) (skipped)\n")
                }
                cases.append(TestCaseReport(name: step.label, status: .skipped))
                planCursor += 1
                continue
            }

            // Collect a contiguous batch of concurrent tests if `step.concurrent && step.kind == "test"`
            var batchSteps: [PlanStep] = [step]
            if step.kind == "test" && step.concurrent {
                var lookahead = planCursor + 1
                while lookahead < plan.count {
                    let next = plan[lookahead]
                    if next.kind == "test" && next.concurrent && !next.skipped && next.suiteID == step.suiteID {
                        batchSteps.append(next)
                        lookahead += 1
                    } else {
                        break
                    }
                }
            }
            planCursor += batchSteps.count

            let stepStartNs = DispatchTime.now().uptimeNanoseconds
            session.lastError = nil

            if batchSteps.count > 1 {
                let indices = batchSteps.map(\.index)
                session.eventLoop.performSync {
                    _ = session.context.objectForKeyedSubscript("__vaStartPlanBatch")?.call(withArguments: [indices])
                }
                let drainOutcome = session.drainUntilIdle(timeout: testTimeoutSec, cancelCheck: cancelCheck)
                if drainOutcome == .cancelled {
                    break
                }
                let outcomes = session.eventLoop.performSync { () -> [(settled: Bool, error: String?, durationMs: Double)] in
                    let arr = session.context.objectForKeyedSubscript("__vaGetBatchState")?.call(withArguments: [])
                    return (0..<batchSteps.count).map { idx in
                        let item = arr?.atIndex(idx)
                        let settled = item?.objectForKeyedSubscript("settled")?.toBool() ?? false
                        let errVal = item?.objectForKeyedSubscript("error")
                        let errStr: String? = (errVal != nil && !errVal!.isNull && !errVal!.isUndefined) ? errVal!.toString() : nil
                        let dur = item?.objectForKeyedSubscript("durationMs")?.toDouble() ?? 0
                        return (settled, errStr, dur)
                    }
                } ?? []

                for (idx, bStep) in batchSteps.enumerated() {
                    let item = idx < outcomes.count ? outcomes[idx] : (false, "Event loop stopped", 0.0)
                    let effectiveError: String?
                    if drainOutcome == .timedOut {
                        effectiveError = "Timed out after \(testTimeoutMs)ms"
                    } else if let err = item.error {
                        effectiveError = err
                    } else if let asyncError = session.lastError {
                        effectiveError = asyncError
                    } else if !item.settled {
                        effectiveError = "Async test/hook promise did not settle"
                    } else {
                        effectiveError = nil
                    }

                    if let effectiveError {
                        fFail += 1
                        if !suppressPerCaseOutput {
                            session.appendStderr("✗ \(bStep.label): \(effectiveError)\n")
                        }
                        cases.append(TestCaseReport(name: bStep.label, status: .failed, durationMs: item.durationMs, error: effectiveError))
                    } else {
                        fPass += 1
                        if !suppressPerCaseOutput {
                            session.appendStdout("✓ \(bStep.label)\n")
                        }
                        cases.append(TestCaseReport(name: bStep.label, status: .passed, durationMs: item.durationMs))
                    }
                }
            } else {
                session.eventLoop.performSync {
                    _ = session.context.objectForKeyedSubscript("__vaStartPlanStep")?.call(withArguments: [step.index])
                }

                let drainOutcome = session.drainUntilIdle(timeout: testTimeoutSec, cancelCheck: cancelCheck)
                if drainOutcome == .cancelled {
                    break
                }

                let stepDurMs = Double(DispatchTime.now().uptimeNanoseconds &- stepStartNs) / 1_000_000.0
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
                    effectiveError = "Timed out after \(testTimeoutMs)ms"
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
                        if !suppressPerCaseOutput {
                            session.appendStderr("✗ \(step.label): \(effectiveError)\n")
                        }
                        cases.append(TestCaseReport(name: step.label, status: .failed, durationMs: stepDurMs, error: effectiveError))
                    } else {
                        fPass += 1
                        if !suppressPerCaseOutput {
                            session.appendStdout("✓ \(step.label)\n")
                        }
                        cases.append(TestCaseReport(name: step.label, status: .passed, durationMs: stepDurMs))
                    }
                } else if let effectiveError {
                    fFail += 1
                    if !suppressPerCaseOutput {
                        session.appendStderr("✗ \(step.label) (\(step.kind)): \(effectiveError)\n")
                    }
                    cases.append(TestCaseReport(name: "\(step.label) (\(step.kind))", status: .failed, durationMs: stepDurMs, error: effectiveError))
                }
            }
        }

        let expectCount = session.eventLoop.performSync {
            Int(session.context.objectForKeyedSubscript("__vaGetExpectCallCount")?.call(withArguments: [])?.toInt32() ?? 0)
        } ?? 0
        let snap = session.snapshotOutput()
        let fileDurMs = Double(DispatchTime.now().uptimeNanoseconds &- fileStartNs) / 1_000_000.0
        return TestFileReport(
            filePath: file,
            passCount: fPass,
            failCount: fFail,
            skipCount: fSkip,
            durationMs: fileDurMs,
            stdout: snap.stdout,
            stderr: snap.stderr,
            cases: cases,
            fileError: nil,
            workerIndex: workerIndex,
            expectCallCount: expectCount
        )
    }

    private struct PlanStep {
        let index: Int
        let kind: String
        let label: String
        let skipped: Bool
        let concurrent: Bool
        let suiteID: Int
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
                let concurrent = item.objectForKeyedSubscript("concurrent")?.toBool() ?? false
                let suiteID = Int(item.objectForKeyedSubscript("suiteId")?.toInt32() ?? 0)
                steps.append(PlanStep(
                    index: idx,
                    kind: kind,
                    label: label,
                    skipped: skipped,
                    concurrent: concurrent,
                    suiteID: suiteID
                ))
            }
            return steps
        } ?? []
    }

    private static func jsonLiteral(_ value: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [value]),
           let str = String(data: data, encoding: .utf8),
           str.count >= 2
        {
            return String(str.dropFirst().dropLast())
        }
        return "\"node\""
    }

    // MARK: - Test File Discovery

    static func discoverTestFiles(
        targets: [String],
        cwd: String,
        sandbox: SandboxPolicy,
        searchBaseDir: String? = nil,
        includeGlobs: [String] = [],
        excludeGlobs: [String] = [],
        testRegexes: [String] = []
    ) -> Result<[String], SandboxError> {
        let fm = FileManager.default
        let effectiveBaseDir = searchBaseDir ?? cwd
        let searchRoots: [String]
        if targets.isEmpty {
            searchRoots = [effectiveBaseDir]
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

        let normalizedCwd = (try? SandboxPolicy.normalize(cwd)) ?? cwd
        let cwdPrefix = normalizedCwd.hasSuffix("/") ? normalizedCwd : normalizedCwd + "/"
        let normalizedBase = (try? SandboxPolicy.normalize(effectiveBaseDir)) ?? effectiveBaseDir
        let basePrefix = normalizedBase.hasSuffix("/") ? normalizedBase : normalizedBase + "/"
        let compiledRegexes = testRegexes.compactMap { try? NSRegularExpression(pattern: $0) }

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
                if rel.hasPrefix("node_modules/") || rel.hasPrefix(".git/") || rel.contains("/node_modules/") || rel.contains("/__snapshots__/") {
                    continue
                }
                let full = (root as NSString).appendingPathComponent(rel)
                guard case let .success(safePath) = sandbox.resolvePath(full, relativeTo: cwd) else {
                    continue
                }
                var itemIsDir: ObjCBool = false
                if fm.fileExists(atPath: safePath, isDirectory: &itemIsDir), itemIsDir.boolValue {
                    continue
                }

                let relFromCwd = safePath.hasPrefix(cwdPrefix)
                    ? String(safePath.dropFirst(cwdPrefix.count))
                    : rel
                let relFromBase = safePath.hasPrefix(basePrefix)
                    ? String(safePath.dropFirst(basePrefix.count))
                    : relFromCwd

                if !includeGlobs.isEmpty {
                    if TestConfigLoader.matchesGlobs(
                        relativePath: relFromCwd,
                        include: includeGlobs,
                        exclude: excludeGlobs,
                        additionalPaths: [relFromBase, safePath]
                    ) {
                        collected.append(safePath)
                    }
                    continue
                }

                if !excludeGlobs.isEmpty,
                   !TestConfigLoader.matchesGlobs(
                       relativePath: relFromCwd,
                       include: [],
                       exclude: excludeGlobs,
                       additionalPaths: [relFromBase, safePath]
                   )
                {
                    continue
                }

                if !compiledRegexes.isEmpty {
                    let matchedRegex = compiledRegexes.contains { regex in
                        let relNS = relFromBase as NSString
                        if regex.firstMatch(in: relFromBase, range: NSRange(location: 0, length: relNS.length)) != nil {
                            return true
                        }
                        let fullNS = safePath as NSString
                        return regex.firstMatch(in: safePath, range: NSRange(location: 0, length: fullNS.length)) != nil
                    }
                    if matchedRegex {
                        collected.append(safePath)
                    }
                    continue
                }

                let name = (rel as NSString).lastPathComponent
                if isDefaultTestFilename(name) {
                    collected.append(safePath)
                }
            }
        }
        return .success(Array(Set(collected)).sorted())
    }

    private static func isDefaultTestFilename(_ name: String) -> Bool {
        name.hasSuffix(".test.ts") || name.hasSuffix(".test.tsx")
            || name.hasSuffix(".test.js") || name.hasSuffix(".test.jsx")
            || name.hasSuffix(".test.mts") || name.hasSuffix(".test.mjs")
            || name.hasSuffix(".test.cts") || name.hasSuffix(".test.cjs")
            || name.hasSuffix(".spec.ts") || name.hasSuffix(".spec.tsx")
            || name.hasSuffix(".spec.js") || name.hasSuffix(".spec.jsx")
            || name.hasSuffix(".spec.mts") || name.hasSuffix(".spec.mjs")
            || name.hasSuffix(".spec.cts") || name.hasSuffix(".spec.cjs")
    }

    // MARK: - Unified `bun:test`, `vitest`, `jest` & `node:test` JS Harness

    private static let testHarnessJS = """
    var __vaSuiteIdSeq = 1;
    var __vaSuiteStack = [];
    var __vaRootSuite = {
        id: 0,
        name: "",
        fullName: "",
        skip: false,
        only: false,
        concurrent: false,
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
        var fullName = parent.fullName ? (parent.fullName + " > " + name) : String(name);
        var suite = {
            id: __vaSuiteIdSeq++,
            name: String(name),
            fullName: fullName,
            skip: parent.skip || Boolean(opts.skip),
            only: Boolean(opts.only),
            concurrent: opts.concurrent !== undefined ? Boolean(opts.concurrent) : parent.concurrent,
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
            if (typeof fn === "function") fn();
        } finally {
            __vaSuiteStack.pop();
        }
    }

    function __vaParseEachTable(table) {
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
            str = str.replace(/%([sdifoOj%#])/g, function(m, spec) {
                if (spec === "%") return "%";
                if (spec === "#") return String(idx);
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
            str = str.replace(/%s/g, __vaFormatArg(row)).replace(/%#/g, String(idx));
            return str;
        }
        return str.replace(/%s/g, String(row)).replace(/%i|%d/g, String(row)).replace(/%#/g, String(idx));
    }

    function __vaMakeDescribeVariant(baseOpts) {
        baseOpts = baseOpts || {};
        function d(name, fn) {
            __vaCreateSuite(name, fn, baseOpts);
        }
        d.skip = function(name, fn) {
            __vaCreateSuite(name, fn, Object.assign({}, baseOpts, { skip: true }));
        };
        d.only = function(name, fn) {
            __vaCreateSuite(name, fn, Object.assign({}, baseOpts, { only: true }));
        };
        d.todo = function(name) {
            __vaCreateSuite(String(name) + " [todo]", function() {}, Object.assign({}, baseOpts, { skip: true }));
        };
        d.skipIf = function(cond) {
            return cond ? __vaMakeDescribeVariant(Object.assign({}, baseOpts, { skip: true })) : d;
        };
        d.runIf = function(cond) {
            return cond ? d : __vaMakeDescribeVariant(Object.assign({}, baseOpts, { skip: true }));
        };
        d.each = function(table) {
            var args = Array.prototype.slice.call(arguments);
            var rows = __vaParseEachTable.apply(undefined, args);
            return function(title, fn) {
                for (var i = 0; i < rows.length; i++) {
                    (function(row, idx) {
                        var label = __vaFormatEachTitle(title, row, idx);
                        d(label, function() {
                            if (Array.isArray(row)) fn.apply(undefined, row);
                            else fn(row);
                        });
                    })(rows[i], i);
                }
            };
        };
        d.for = function(table) {
            var args = Array.prototype.slice.call(arguments);
            var rows = __vaParseEachTable.apply(undefined, args);
            return function(title, fn) {
                for (var i = 0; i < rows.length; i++) {
                    (function(row, idx) {
                        var label = __vaFormatEachTitle(title, row, idx);
                        d(label, function() {
                            fn(row);
                        });
                    })(rows[i], i);
                }
            };
        };
        return d;
    }

    var describe = __vaMakeDescribeVariant({});
    describe.concurrent = __vaMakeDescribeVariant({ concurrent: true });
    describe.sequential = __vaMakeDescribeVariant({ concurrent: false });

    function beforeAll(fn) { __vaCurrentSuite().beforeAll.push(fn); }
    function afterAll(fn) { __vaCurrentSuite().afterAll.push(fn); }
    function beforeEach(fn) { __vaCurrentSuite().beforeEach.push(fn); }
    function afterEach(fn) { __vaCurrentSuite().afterEach.push(fn); }

    var __vaActiveTestContext = null;
    function onTestFinished(fn) {
        if (typeof fn !== "function") return;
        if (__vaActiveTestContext && Array.isArray(__vaActiveTestContext.onFinishedHooks)) {
            __vaActiveTestContext.onFinishedHooks.push(fn);
        } else {
            throw new Error("onTestFinished() must be called inside a running test");
        }
    }

    function __vaRegisterTest(name, fn, opts) {
        opts = opts || {};
        var suite = __vaCurrentSuite();
        var isConcurrent = opts.concurrent !== undefined ? Boolean(opts.concurrent) : Boolean(suite.concurrent);
        suite.tests.push({
            name: String(name),
            fn: fn || function() {},
            skip: suite.skip || Boolean(opts.skip),
            only: Boolean(opts.only),
            concurrent: isConcurrent,
            fails: Boolean(opts.fails),
            passTestCtx: opts.passTestCtx !== false
        });
    }

    function __vaMakeTestVariant(baseOpts) {
        baseOpts = baseOpts || {};
        function t(name, fnOrOpts, maybeFn) {
            var fn = typeof fnOrOpts === "function" ? fnOrOpts : maybeFn;
            var callOpts = (typeof fnOrOpts === "object" && fnOrOpts !== null) ? fnOrOpts : {};
            var merged = Object.assign({}, baseOpts, callOpts);
            __vaRegisterTest(name, fn, merged);
        }
        t.skip = function(name, fn) {
            __vaRegisterTest(name, fn || function() {}, Object.assign({}, baseOpts, { skip: true }));
        };
        t.todo = function(name) {
            __vaRegisterTest(String(name) + " [todo]", function() {}, Object.assign({}, baseOpts, { skip: true }));
        };
        t.only = function(name, fn) {
            __vaRegisterTest(name, fn, Object.assign({}, baseOpts, { only: true }));
        };
        t.skipIf = function(cond) {
            return cond ? __vaMakeTestVariant(Object.assign({}, baseOpts, { skip: true })) : t;
        };
        t.runIf = function(cond) {
            return cond ? t : __vaMakeTestVariant(Object.assign({}, baseOpts, { skip: true }));
        };
        t.each = function(table) {
            var args = Array.prototype.slice.call(arguments);
            var rows = __vaParseEachTable.apply(undefined, args);
            return function(title, fn) {
                for (var i = 0; i < rows.length; i++) {
                    (function(row, idx) {
                        var label = __vaFormatEachTitle(title, row, idx);
                        __vaRegisterTest(label, function() {
                            if (Array.isArray(row)) return fn.apply(undefined, row);
                            return fn(row);
                        }, Object.assign({}, baseOpts, { passTestCtx: false }));
                    })(rows[i], i);
                }
            };
        };
        t.for = function(table) {
            var args = Array.prototype.slice.call(arguments);
            var rows = __vaParseEachTable.apply(undefined, args);
            return function(title, fn) {
                for (var i = 0; i < rows.length; i++) {
                    (function(row, idx) {
                        var label = __vaFormatEachTitle(title, row, idx);
                        __vaRegisterTest(label, function(testCtx) {
                            return fn(row, testCtx);
                        }, baseOpts);
                    })(rows[i], i);
                }
            };
        };
        return t;
    }

    var test = __vaMakeTestVariant({});
    test.concurrent = __vaMakeTestVariant({ concurrent: true });
    test.sequential = __vaMakeTestVariant({ concurrent: false });
    test.fails = __vaMakeTestVariant({ fails: true });
    test.concurrent.fails = __vaMakeTestVariant({ concurrent: true, fails: true });
    test.fails.concurrent = test.concurrent.fails;
    test.skipIf = function(cond) { return cond ? test.skip : test; };
    test.runIf = function(cond) { return cond ? test : test.skip; };
    var it = test;

    // ---- Formatting & Pretty Print ----
    function __vaPrettyFormat(val) {
        if (globalThis.__vibearborTestRuntime && typeof globalThis.__vibearborTestRuntime.prettyFormat === "function") {
            try {
                return globalThis.__vibearborTestRuntime.prettyFormat(val);
            } catch (_) {}
        }
        return __vaFormatArg(val);
    }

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
    var __vaExpectCallCount = 0;
    var __vaCurrentTestCtx = null;
    var __vaCustomMatchers = {};

    function __vaGetExpectCallCount() {
        return __vaExpectCallCount;
    }

    function __vaRecordAssertion(boundTestCtx) {
        __vaExpectCallCount += 1;
        var ctxObj = boundTestCtx || __vaActiveTestContext || __vaCurrentTestCtx;
        if (ctxObj) {
            ctxObj.assertionsCount = (ctxObj.assertionsCount || 0) + 1;
        }
    }

    function __vaAttachExpectHelpers(fn, boundTestCtx) {
        fn.any = function(ctor) {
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
        fn.anything = function() {
            return __vaAsymmetric("anything", function(val) { return val !== null && val !== undefined; }, "Anything");
        };
        fn.objectContaining = function(subset) {
            return __vaAsymmetric("objectContaining", function(val) { return __vaMatchObject(val, subset); }, "ObjectContaining");
        };
        fn.arrayContaining = function(expectedArr) {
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
        fn.stringContaining = function(sub) {
            return __vaAsymmetric("stringContaining", function(val) {
                return typeof val === "string" && val.indexOf(String(sub)) !== -1;
            }, "StringContaining");
        };
        fn.stringMatching = function(pattern) {
            var re = pattern instanceof RegExp ? pattern : new RegExp(String(pattern));
            return __vaAsymmetric("stringMatching", function(val) {
                return typeof val === "string" && re.test(val);
            }, "StringMatching");
        };
        fn.closeTo = function(expected, numDigits) {
            var digits = numDigits !== undefined ? numDigits : 2;
            var precision = Math.pow(10, -digits) / 2;
            return __vaAsymmetric("closeTo", function(val) {
                return typeof val === "number" && Math.abs(val - expected) < precision;
            }, "CloseTo<" + expected + ">");
        };
        fn.not = {
            objectContaining: function(subset) {
                return __vaAsymmetric("not.objectContaining", function(val) { return !__vaMatchObject(val, subset); }, "NotObjectContaining");
            },
            arrayContaining: function(expectedArr) {
                return __vaAsymmetric("not.arrayContaining", function(val) {
                    if (!Array.isArray(val)) return true;
                    for (var i = 0; i < expectedArr.length; i++) {
                        var found = false;
                        for (var j = 0; j < val.length; j++) {
                            if (__vaDeepEqual(val[j], expectedArr[i], false)) { found = true; break; }
                        }
                        if (!found) return true;
                    }
                    return false;
                }, "NotArrayContaining");
            },
            stringContaining: function(sub) {
                return __vaAsymmetric("not.stringContaining", function(val) {
                    return typeof val !== "string" || val.indexOf(String(sub)) === -1;
                }, "NotStringContaining");
            },
            stringMatching: function(pattern) {
                var re = pattern instanceof RegExp ? pattern : new RegExp(String(pattern));
                return __vaAsymmetric("not.stringMatching", function(val) {
                    return typeof val !== "string" || !re.test(val);
                }, "NotStringMatching");
            }
        };
        fn.extend = function(matchersObj) {
            if (matchersObj && typeof matchersObj === "object") {
                var keys = Object.keys(matchersObj);
                for (var i = 0; i < keys.length; i++) {
                    __vaCustomMatchers[keys[i]] = matchersObj[keys[i]];
                }
            }
        };
        fn.assertions = function(n) {
            var ctxObj = boundTestCtx || __vaActiveTestContext || __vaCurrentTestCtx;
            if (ctxObj) {
                ctxObj.expectedAssertions = Number(n);
            }
        };
        fn.hasAssertions = function() {
            var ctxObj = boundTestCtx || __vaActiveTestContext || __vaCurrentTestCtx;
            if (ctxObj) {
                ctxObj.hasAssertionsRequired = true;
            }
        };
        fn.unreachable = function(msg) {
            throw new Error(msg !== undefined ? String(msg) : "Reached unreachable code");
        };
        return fn;
    }

    function __vaObjectValues(obj) {
        if (obj instanceof Map) return Array.from(obj.values());
        return Object.keys(obj).map(function(k) { return obj[k]; });
    }

    function __vaObjectEntries(obj) {
        if (obj instanceof Map) return Array.from(obj.entries());
        return Object.keys(obj).map(function(k) { return [k, obj[k]]; });
    }

    function __vaHasOwnOrMapKey(obj, key) {
        if (obj === null || typeof obj !== "object") return false;
        if (obj instanceof Map) return obj.has(key);
        return Object.prototype.hasOwnProperty.call(obj, key);
    }

    function __vaGetKeyVal(obj, key) {
        return obj instanceof Map ? obj.get(key) : obj[key];
    }

    function __vaCreateExpect(boundTestName, boundTestCtx) {
        function scopedExpect(actual) {
            function makeMatchers(negated, promiseMode) {
                function check(cond, msg) {
                    __vaRecordAssertion(boundTestCtx);
                    var ok = negated ? !cond : cond;
                    if (!ok) throw new Error(msg);
                }

                function buildSync(val) {
                    var base = {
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
                        toHaveBeenNthCalledWith: function(nth) {
                            var expectedArgs = Array.prototype.slice.call(arguments, 1);
                            var calls = val && val.mock ? val.mock.calls : [];
                            var idx = Number(nth) - 1;
                            var call = (idx >= 0 && idx < calls.length) ? calls[idx] : undefined;
                            check(idx >= 0 && idx < calls.length && __vaDeepEqual(call, expectedArgs, false), "Expected call #" + nth + " to be " + __vaFormatArg(expectedArgs) + ", got " + __vaFormatArg(call));
                        },
                        toHaveReturned: function() {
                            var results = val && val.mock ? val.mock.results : [];
                            var ok = results.some(function(r) { return r && r.type === "return"; });
                            check(ok, "Expected mock to have returned");
                        },
                        toHaveReturnedTimes: function(n) {
                            var results = val && val.mock ? val.mock.results : [];
                            var count = results.filter(function(r) { return r && r.type === "return"; }).length;
                            check(count === n, "Expected mock to have returned " + n + " times, got " + count);
                        },
                        toHaveReturnedWith: function(expected) {
                            var results = val && val.mock ? val.mock.results : [];
                            var ok = results.some(function(r) { return r && r.type === "return" && __vaDeepEqual(r.value, expected, false); });
                            check(ok, "Expected mock to have returned with " + __vaFormatArg(expected));
                        },
                        toHaveLastReturnedWith: function(expected) {
                            var results = val && val.mock ? val.mock.results : [];
                            var last = results.length > 0 ? results[results.length - 1] : null;
                            check(Boolean(last && last.type === "return" && __vaDeepEqual(last.value, expected, false)), "Expected last return to be " + __vaFormatArg(expected));
                        },
                        toHaveNthReturnedWith: function(nth, expected) {
                            var results = val && val.mock ? val.mock.results : [];
                            var idx = Number(nth) - 1;
                            var item = (idx >= 0 && idx < results.length) ? results[idx] : null;
                            check(Boolean(item && item.type === "return" && __vaDeepEqual(item.value, expected, false)), "Expected return #" + nth + " to be " + __vaFormatArg(expected));
                        },
                        toStartWith: function(prefix) {
                            var p = String(prefix);
                            check(typeof val === "string" && val.indexOf(p) === 0, "Expected " + __vaFormatArg(val) + " to start with " + __vaFormatArg(p));
                        },
                        toEndWith: function(suffix) {
                            var s = String(suffix);
                            check(typeof val === "string" && val.slice(val.length - s.length) === s && val.length >= s.length, "Expected " + __vaFormatArg(val) + " to end with " + __vaFormatArg(s));
                        },
                        toInclude: function(sub) {
                            var ok = typeof val === "string" ? val.indexOf(String(sub)) !== -1 : (Array.isArray(val) ? val.indexOf(sub) !== -1 : false);
                            check(ok, "Expected " + __vaFormatArg(val) + " to include " + __vaFormatArg(sub));
                        },
                        toIncludeRepeated: function(sub, times) {
                            var s = String(sub);
                            var count = 0;
                            if (typeof val === "string" && s.length > 0) {
                                var pos = 0;
                                while ((pos = val.indexOf(s, pos)) !== -1) {
                                    count += 1;
                                    pos += s.length;
                                }
                            }
                            check(typeof val === "string" && count === Number(times), "Expected " + __vaFormatArg(val) + " to include " + __vaFormatArg(s) + " " + times + " times (found " + count + ")");
                        },
                        toIncludeMultiple: function(subs) {
                            var ok = typeof val === "string" && Array.isArray(subs) && subs.every(function(s) { return val.indexOf(String(s)) !== -1; });
                            check(ok, "Expected " + __vaFormatArg(val) + " to include all of " + __vaFormatArg(subs));
                        },
                        toBeOneOf: function(arr) {
                            var ok = Array.isArray(arr) && arr.some(function(item) { return __vaDeepEqual(val, item, false); });
                            check(ok, "Expected " + __vaFormatArg(val) + " to be one of " + __vaFormatArg(arr));
                        },
                        toBeEmpty: function() {
                            var ok = false;
                            if (typeof val === "string" || Array.isArray(val)) ok = val.length === 0;
                            else if (val instanceof Set || val instanceof Map) ok = val.size === 0;
                            else if (val !== null && typeof val === "object") ok = Object.keys(val).length === 0;
                            check(ok, "Expected " + __vaFormatArg(val) + " to be empty");
                        },
                        toBeString: function() {
                            check(typeof val === "string" || val instanceof String, "Expected " + __vaFormatArg(val) + " to be a string");
                        },
                        toBeArray: function() {
                            check(Array.isArray(val), "Expected " + __vaFormatArg(val) + " to be an array");
                        },
                        toBeArrayOfSize: function(n) {
                            check(Array.isArray(val) && val.length === n, "Expected array of size " + n);
                        },
                        toBeBoolean: function() {
                            check(typeof val === "boolean" || val instanceof Boolean, "Expected " + __vaFormatArg(val) + " to be a boolean");
                        },
                        toBeTrue: function() {
                            check(val === true, "Expected " + __vaFormatArg(val) + " to be true");
                        },
                        toBeFalse: function() {
                            check(val === false, "Expected " + __vaFormatArg(val) + " to be false");
                        },
                        toBeNumber: function() {
                            check(typeof val === "number", "Expected " + __vaFormatArg(val) + " to be a number");
                        },
                        toBeInteger: function() {
                            check(typeof val === "number" && Number.isInteger(val), "Expected " + __vaFormatArg(val) + " to be an integer");
                        },
                        toBeFinite: function() {
                            check(typeof val === "number" && Number.isFinite(val), "Expected " + __vaFormatArg(val) + " to be finite");
                        },
                        toBePositive: function() {
                            check(typeof val === "number" && Number.isFinite(val) && val > 0, "Expected " + __vaFormatArg(val) + " to be positive");
                        },
                        toBeNegative: function() {
                            check(typeof val === "number" && Number.isFinite(val) && val < 0, "Expected " + __vaFormatArg(val) + " to be negative");
                        },
                        toBeEven: function() {
                            check(typeof val === "number" && Number.isInteger(val) && val % 2 === 0, "Expected " + __vaFormatArg(val) + " to be even");
                        },
                        toBeOdd: function() {
                            check(typeof val === "number" && Number.isInteger(val) && Math.abs(val % 2) === 1, "Expected " + __vaFormatArg(val) + " to be odd");
                        },
                        toBeWithin: function(start, end) {
                            check(typeof val === "number" && val >= start && val < end, "Expected " + val + " to be within [" + start + ", " + end + ")");
                        },
                        toBeFunction: function() {
                            check(typeof val === "function", "Expected " + __vaFormatArg(val) + " to be a function");
                        },
                        toBeObject: function() {
                            check(val !== null && typeof val === "object" && !Array.isArray(val), "Expected " + __vaFormatArg(val) + " to be an object");
                        },
                        toBeEmptyObject: function() {
                            check(val !== null && typeof val === "object" && !Array.isArray(val) && Object.keys(val).length === 0, "Expected " + __vaFormatArg(val) + " to be an empty object");
                        },
                        toBeDate: function() {
                            check(val instanceof Date, "Expected " + __vaFormatArg(val) + " to be a Date");
                        },
                        toBeValidDate: function() {
                            check(val instanceof Date && !Number.isNaN(val.getTime()), "Expected " + __vaFormatArg(val) + " to be a valid Date");
                        },
                        toBeSymbol: function() {
                            check(typeof val === "symbol", "Expected " + __vaFormatArg(val) + " to be a symbol");
                        },
                        toBeNil: function() {
                            check(val === null || val === undefined, "Expected " + __vaFormatArg(val) + " to be null or undefined");
                        },
                        toContainKey: function(key) {
                            check(__vaHasOwnOrMapKey(val, key), "Expected object to contain key " + __vaFormatArg(key));
                        },
                        toContainKeys: function(keys) {
                            var ok = val !== null && typeof val === "object" && Array.isArray(keys) && keys.every(function(k) { return __vaHasOwnOrMapKey(val, k); });
                            check(ok, "Expected object to contain keys " + __vaFormatArg(keys));
                        },
                        toContainAllKeys: function(keys) {
                            var actualKeys = val !== null && typeof val === "object" ? (val instanceof Map ? Array.from(val.keys()) : Object.keys(val)) : [];
                            var ok = val !== null && typeof val === "object" && Array.isArray(keys) && actualKeys.length === keys.length && keys.every(function(k) { return __vaHasOwnOrMapKey(val, k); });
                            check(ok, "Expected object to contain all keys " + __vaFormatArg(keys));
                        },
                        toContainAnyKeys: function(keys) {
                            var ok = val !== null && typeof val === "object" && Array.isArray(keys) && keys.some(function(k) { return __vaHasOwnOrMapKey(val, k); });
                            check(ok, "Expected object to contain any key of " + __vaFormatArg(keys));
                        },
                        toContainValue: function(expectedVal) {
                            var vals = val !== null && typeof val === "object" ? __vaObjectValues(val) : [];
                            var ok = vals.some(function(v) { return __vaDeepEqual(v, expectedVal, false); });
                            check(ok, "Expected object to contain value " + __vaFormatArg(expectedVal));
                        },
                        toContainValues: function(expectedVals) {
                            var vals = val !== null && typeof val === "object" ? __vaObjectValues(val) : [];
                            var ok = val !== null && typeof val === "object" && Array.isArray(expectedVals) && expectedVals.every(function(ev) {
                                return vals.some(function(v) { return __vaDeepEqual(v, ev, false); });
                            });
                            check(ok, "Expected object to contain values " + __vaFormatArg(expectedVals));
                        },
                        toContainAllValues: function(expectedVals) {
                            var vals = val !== null && typeof val === "object" ? __vaObjectValues(val) : [];
                            var ok = false;
                            if (val !== null && typeof val === "object" && Array.isArray(expectedVals) && vals.length === expectedVals.length) {
                                var used = [];
                                ok = expectedVals.every(function(ev) {
                                    for (var i = 0; i < vals.length; i++) {
                                        if (!used[i] && __vaDeepEqual(vals[i], ev, false)) { used[i] = true; return true; }
                                    }
                                    return false;
                                });
                            }
                            check(ok, "Expected object to contain all values " + __vaFormatArg(expectedVals));
                        },
                        toContainAnyValues: function(expectedVals) {
                            var vals = val !== null && typeof val === "object" ? __vaObjectValues(val) : [];
                            var ok = val !== null && typeof val === "object" && Array.isArray(expectedVals) && expectedVals.some(function(ev) {
                                return vals.some(function(v) { return __vaDeepEqual(v, ev, false); });
                            });
                            check(ok, "Expected object to contain any value of " + __vaFormatArg(expectedVals));
                        },
                        toContainEntry: function(entry) {
                            var ok = val !== null && typeof val === "object" && Array.isArray(entry) && entry.length >= 2 && __vaHasOwnOrMapKey(val, entry[0]) && __vaDeepEqual(__vaGetKeyVal(val, entry[0]), entry[1], false);
                            check(ok, "Expected object to contain entry " + __vaFormatArg(entry));
                        },
                        toContainEntries: function(entries) {
                            var ok = val !== null && typeof val === "object" && Array.isArray(entries) && entries.every(function(e) {
                                return Array.isArray(e) && e.length >= 2 && __vaHasOwnOrMapKey(val, e[0]) && __vaDeepEqual(__vaGetKeyVal(val, e[0]), e[1], false);
                            });
                            check(ok, "Expected object to contain entries " + __vaFormatArg(entries));
                        },
                        toContainAllEntries: function(entries) {
                            var actualEntries = val !== null && typeof val === "object" ? __vaObjectEntries(val) : [];
                            var ok = val !== null && typeof val === "object" && Array.isArray(entries) && actualEntries.length === entries.length && entries.every(function(e) {
                                return Array.isArray(e) && e.length >= 2 && __vaHasOwnOrMapKey(val, e[0]) && __vaDeepEqual(__vaGetKeyVal(val, e[0]), e[1], false);
                            });
                            check(ok, "Expected object to contain all entries " + __vaFormatArg(entries));
                        },
                        toContainAnyEntries: function(entries) {
                            var ok = val !== null && typeof val === "object" && Array.isArray(entries) && entries.some(function(e) {
                                return Array.isArray(e) && e.length >= 2 && __vaHasOwnOrMapKey(val, e[0]) && __vaDeepEqual(__vaGetKeyVal(val, e[0]), e[1], false);
                            });
                            check(ok, "Expected object to contain any entry of " + __vaFormatArg(entries));
                        },
                        toIncludeAllMembers: function(members) {
                            var ok = Array.isArray(val) && Array.isArray(members) && members.every(function(m) {
                                return val.some(function(item) { return __vaDeepEqual(item, m, false); });
                            });
                            check(ok, "Expected " + __vaFormatArg(val) + " to include all members " + __vaFormatArg(members));
                        },
                        toIncludeAnyMembers: function(members) {
                            var ok = Array.isArray(val) && Array.isArray(members) && members.some(function(m) {
                                return val.some(function(item) { return __vaDeepEqual(item, m, false); });
                            });
                            check(ok, "Expected " + __vaFormatArg(val) + " to include any member of " + __vaFormatArg(members));
                        },
                        toIncludeSameMembers: function(members) {
                            var ok = false;
                            if (Array.isArray(val) && Array.isArray(members) && val.length === members.length) {
                                var used = [];
                                ok = members.every(function(m) {
                                    for (var i = 0; i < val.length; i++) {
                                        if (!used[i] && __vaDeepEqual(val[i], m, false)) { used[i] = true; return true; }
                                    }
                                    return false;
                                });
                            }
                            check(ok, "Expected " + __vaFormatArg(val) + " to include same members as " + __vaFormatArg(members));
                        },
                        toSatisfy: function(pred) {
                            check(typeof pred === "function" && Boolean(pred(val)), "Expected " + __vaFormatArg(val) + " to satisfy predicate");
                        },
                        toSatisfyAll: function(pred) {
                            check(Array.isArray(val) && typeof pred === "function" && val.every(function(item) { return Boolean(pred(item)); }), "Expected all items to satisfy predicate");
                        },
                        toSatisfyAny: function(pred) {
                            check(Array.isArray(val) && typeof pred === "function" && val.some(function(item) { return Boolean(pred(item)); }), "Expected at least one item to satisfy predicate");
                        },
                        toMatchSnapshot: function(hint) {
                            __vaRecordAssertion(boundTestCtx);
                            var formatted = __vaPrettyFormat(val);
                            var res = __vaMatchSnapshot(hint ? String(hint) : "", formatted, false, null, boundTestName || null);
                            if (!res || !res.ok) {
                                throw new Error((res && res.error) ? res.error : "Snapshot mismatch");
                            }
                        },
                        toMatchInlineSnapshot: function(expectedInline) {
                            __vaRecordAssertion(boundTestCtx);
                            var formatted = __vaPrettyFormat(val);
                            var hasArg = arguments.length >= 1 && expectedInline !== undefined;
                            var res = __vaMatchSnapshot("", formatted, true, hasArg ? String(expectedInline) : null, boundTestName || null);
                            if (!res || !res.ok) {
                                throw new Error((res && res.error) ? res.error : "Inline snapshot mismatch");
                            }
                        },
                        toMatchFileSnapshot: function(filePath) {
                            if (negated) {
                                return Promise.reject(new Error("toMatchFileSnapshot cannot be used with .not"));
                            }
                            var rawContent = (typeof val === "string") ? val : __vaPrettyFormat(val);
                            var target = String(filePath);
                            return Promise.resolve().then(function() {
                                __vaRecordAssertion(boundTestCtx);
                                var res = __vaMatchFileSnapshot(target, rawContent);
                                if (!res || !res.ok) {
                                    throw new Error((res && res.error) ? res.error : "File snapshot mismatch");
                                }
                            });
                        },
                        toThrowErrorMatchingSnapshot: function(hint) {
                            __vaRecordAssertion(boundTestCtx);
                            var threw = false;
                            var caught;
                            if (promiseMode === "rejects") {
                                threw = true;
                                caught = val;
                            } else {
                                try { val(); } catch (e) { threw = true; caught = e; }
                            }
                            if (!threw) {
                                throw new Error("Expected function to throw for toThrowErrorMatchingSnapshot()");
                            }
                            var msg = (caught && caught.message !== undefined) ? String(caught.message) : String(caught);
                            var formatted = __vaPrettyFormat(msg);
                            var res = __vaMatchSnapshot(hint ? String(hint) : "", formatted, false, null, boundTestName || null);
                            if (!res || !res.ok) {
                                throw new Error((res && res.error) ? res.error : "Snapshot mismatch");
                            }
                        }
                    };
                    var customNames = Object.keys(__vaCustomMatchers);
                    for (var ci = 0; ci < customNames.length; ci++) {
                        (function(mName) {
                            var customFn = __vaCustomMatchers[mName];
                            if (typeof customFn !== "function") return;
                            base[mName] = function() {
                                __vaRecordAssertion(boundTestCtx);
                                var args = [val].concat(Array.prototype.slice.call(arguments));
                                var ctxObj = {
                                    isNot: negated,
                                    promise: promiseMode || "",
                                    equals: function(a, b) { return __vaDeepEqual(a, b, false); },
                                    utils: {}
                                };
                                var out = customFn.apply(ctxObj, args);
                                if (out && typeof out.then === "function") {
                                    return out.then(function(r) {
                                        var pass = Boolean(r && r.pass);
                                        if (negated ? pass : !pass) {
                                            throw new Error(r && typeof r.message === "function" ? r.message() : "Matcher '" + mName + "' failed");
                                        }
                                    });
                                }
                                var pass = Boolean(out && out.pass);
                                if (negated ? pass : !pass) {
                                    throw new Error(out && typeof out.message === "function" ? out.message() : "Matcher '" + mName + "' failed");
                                }
                            };
                        })(customNames[ci]);
                    }
                    return base;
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
        return __vaAttachExpectHelpers(scopedExpect, boundTestCtx);
    }

    var expect = __vaCreateExpect(null, null);

    // ---- Mocks, Spies, Stubs & Fake Timers (`vi`, `jest`, `mock`) ----
    var __vaAllMocks = [];
    var __vaStubbedEnvs = new Map();
    var __vaStubbedGlobals = new Map();
    var __vaActiveFakeClock = null;

    function __vaCreateMockFn(defaultImpl) {
        var impl = defaultImpl;
        var onceQueue = [];
        var restoreFn = null;
        var mockName = "vi.fn()";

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
        mockFn._isMockFunction = true;
        mockFn.getMockName = function() { return mockName; };
        mockFn.mockName = function(n) { mockName = String(n); return mockFn; };
        mockFn.mockImplementation = function(fn) { impl = fn; return mockFn; };
        mockFn.mockImplementationOnce = function(fn) { onceQueue.push(fn); return mockFn; };
        mockFn.mockReturnValue = function(v) { impl = function() { return v; }; return mockFn; };
        mockFn.mockReturnValueOnce = function(v) { onceQueue.push(function() { return v; }); return mockFn; };
        mockFn.mockReturnThis = function() { impl = function() { return this; }; return mockFn; };
        mockFn.mockResolvedValue = function(v) { impl = function() { return Promise.resolve(v); }; return mockFn; };
        mockFn.mockResolvedValueOnce = function(v) { onceQueue.push(function() { return Promise.resolve(v); }); return mockFn; };
        mockFn.mockRejectedValue = function(err) { impl = function() { return Promise.reject(err); }; return mockFn; };
        mockFn.mockRejectedValueOnce = function(err) { onceQueue.push(function() { return Promise.reject(err); }); return mockFn; };
        mockFn.withImplementation = function(tempImpl, cb) {
            var prev = impl;
            impl = tempImpl;
            try {
                var res = cb();
                if (res && typeof res.then === "function") {
                    return res.finally(function() { impl = prev; });
                }
                impl = prev;
                return res;
            } catch (err) {
                impl = prev;
                throw err;
            }
        };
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
            if (restoreFn) {
                var fn = restoreFn;
                restoreFn = null;
                fn();
            }
            return mockFn;
        };
        mockFn._setRestore = function(fn) { restoreFn = fn; };
        __vaAllMocks.push(mockFn);
        return mockFn;
    }

    function __vaAutoMockObject(actual) {
        if (!actual || (typeof actual !== "object" && typeof actual !== "function")) return actual;
        if (typeof actual === "function") return __vaCreateMockFn();
        var out = {};
        var keys = Object.keys(actual);
        for (var i = 0; i < keys.length; i++) {
            var k = keys[i];
            var v = actual[k];
            if (typeof v === "function") {
                out[k] = __vaCreateMockFn().mockName(k);
            } else {
                out[k] = v;
            }
        }
        return out;
    }

    function __vaSpyOn(obj, methodName, accessType) {
        if (!obj || (typeof obj !== "object" && typeof obj !== "function")) {
            throw new TypeError("Cannot spy on primitive or null target");
        }
        if (obj.__vaCjsTarget && methodName !== "default" && methodName in obj.__vaCjsTarget) {
            obj = obj.__vaCjsTarget;
        }
        if (accessType === "get" || accessType === "set") {
            var desc = Object.getOwnPropertyDescriptor(obj, methodName);
            if (!desc || typeof desc[accessType] !== "function") {
                throw new TypeError("Property '" + String(methodName) + "' does not have a " + accessType + "ter");
            }
            if (!desc.configurable) {
                throw new TypeError("Cannot spy on non-configurable property '" + String(methodName) + "'");
            }
            var origAcc = desc[accessType];
            var spyAcc = __vaCreateMockFn(function() { return origAcc.apply(this, arguments); });
            var newDesc = Object.assign({}, desc);
            newDesc[accessType] = spyAcc;
            Object.defineProperty(obj, methodName, newDesc);
            spyAcc._setRestore(function() {
                Object.defineProperty(obj, methodName, desc);
            });
            return spyAcc;
        }
        if (typeof obj[methodName] !== "function") {
            throw new TypeError("Cannot spy on non-function property '" + String(methodName) + "'");
        }
        var hadOwn = Object.prototype.hasOwnProperty.call(obj, methodName);
        var originalDesc = hadOwn ? Object.getOwnPropertyDescriptor(obj, methodName) : null;
        var original = obj[methodName];
        var spy = __vaCreateMockFn(function() {
            return original.apply(this, arguments);
        });
        spy._setRestore(function() {
            if (hadOwn && originalDesc) {
                Object.defineProperty(obj, methodName, originalDesc);
                if (!originalDesc.get && !originalDesc.set && obj[methodName] !== original) {
                    try { obj[methodName] = original; } catch (_e) {}
                }
            } else {
                delete obj[methodName];
                if (obj[methodName] !== original) {
                    try { obj[methodName] = original; } catch (_e) {}
                }
            }
        });
        if (hadOwn && originalDesc && (typeof originalDesc.get === "function" || typeof originalDesc.set === "function")) {
            if (!originalDesc.configurable) {
                throw new TypeError("Cannot spy on non-configurable property '" + String(methodName) + "'");
            }
            Object.defineProperty(obj, methodName, {
                value: spy,
                writable: true,
                enumerable: originalDesc.enumerable,
                configurable: true
            });
        } else if (hadOwn && originalDesc && !originalDesc.writable) {
            if (!originalDesc.configurable) {
                throw new TypeError("Cannot spy on non-writable property '" + String(methodName) + "'");
            }
            Object.defineProperty(obj, methodName, {
                value: spy,
                writable: true,
                enumerable: originalDesc.enumerable,
                configurable: true
            });
        } else {
            obj[methodName] = spy;
        }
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

    function __vaRequireFakeClock() {
        if (!__vaActiveFakeClock) {
            throw new Error("Fake timers are not enabled. Call vi.useFakeTimers() / jest.useFakeTimers() first.");
        }
        return __vaActiveFakeClock;
    }

    var __vaPendingAsyncMocks = [];
    globalThis.__vaFlushAsyncMocks = function() {
        var pending = __vaPendingAsyncMocks.splice(0, __vaPendingAsyncMocks.length);
        if (pending.length === 0) return Promise.resolve();
        var chain = Promise.resolve();
        for (var i = 0; i < pending.length; i++) {
            (function(entry) {
                chain = chain.then(function() {
                    return Promise.resolve(entry.factory(function importOriginal() {
                        return Promise.resolve().then(function() {
                            return __vaImportActual(entry.specifier);
                        });
                    })).then(function(resolvedExports) {
                        __vaRegisterResolvedModuleMock(
                            entry.specifier,
                            resolvedExports === undefined ? {} : resolvedExports
                        );
                    });
                });
            })(pending[i]);
        }
        return chain;
    };

    var vi = {
        fn: __vaCreateMockFn,
        spyOn: __vaSpyOn,
        mock: function(specifier, factory) {
            var spec = String(specifier);
            __vaRegisterModuleMock(spec, factory);
            if (typeof factory === "function" && factory.constructor && factory.constructor.name === "AsyncFunction") {
                __vaPendingAsyncMocks.push({ specifier: spec, factory: factory });
            } else if (factory && (typeof factory === "object" || typeof factory === "function") && typeof factory.then === "function") {
                __vaPendingAsyncMocks.push({ specifier: spec, factory: function() { return factory; } });
            }
            return vi;
        },
        doMock: function(specifier, factory) { __vaRegisterModuleMock(String(specifier), factory); return vi; },
        unmock: function(specifier) { __vaUnregisterModuleMock(String(specifier)); return vi; },
        doUnmock: function(specifier) { __vaUnregisterModuleMock(String(specifier)); return vi; },
        resetModules: function() { __vaResetModules(); return vi; },
        importActual: function(specifier) {
            return Promise.resolve().then(function() { return __vaImportActual(String(specifier)); });
        },
        requireActual: function(specifier) {
            return __vaImportActual(String(specifier));
        },
        importMock: function(specifier) {
            return Promise.resolve().then(function() { return __vaImportMock(String(specifier)); });
        },
        requireMock: function(specifier) {
            return __vaImportMock(String(specifier));
        },
        mocked: function(item) { return item; },
        hoisted: function(fn) { return typeof fn === "function" ? fn() : fn; },
        stubEnv: function(name, value) {
            var key = String(name);
            var envObj = (typeof process !== "undefined" && process.env) ? process.env : __vaEnv;
            if (!__vaStubbedEnvs.has(key)) {
                var existed = Object.prototype.hasOwnProperty.call(envObj, key);
                __vaStubbedEnvs.set(key, { existed: existed, value: envObj[key] });
            }
            if (value === undefined) {
                delete envObj[key];
                if (__vaEnv && __vaEnv !== envObj) delete __vaEnv[key];
            } else {
                envObj[key] = String(value);
                if (__vaEnv && __vaEnv !== envObj) __vaEnv[key] = String(value);
            }
            return vi;
        },
        unstubAllEnvs: function() {
            var envObj = (typeof process !== "undefined" && process.env) ? process.env : __vaEnv;
            __vaStubbedEnvs.forEach(function(saved, key) {
                if (saved.existed) {
                    envObj[key] = saved.value;
                    if (__vaEnv && __vaEnv !== envObj) __vaEnv[key] = saved.value;
                } else {
                    delete envObj[key];
                    if (__vaEnv && __vaEnv !== envObj) delete __vaEnv[key];
                }
            });
            __vaStubbedEnvs.clear();
            return vi;
        },
        stubGlobal: function(name, value) {
            var key = String(name);
            var prev = Object.getOwnPropertyDescriptor(globalThis, key);
            if (!prev || prev.configurable) {
                if (!__vaStubbedGlobals.has(key)) {
                    __vaStubbedGlobals.set(key, { mode: "descriptor", desc: prev });
                }
                Object.defineProperty(globalThis, key, {
                    value: value,
                    writable: true,
                    enumerable: true,
                    configurable: true
                });
            } else if (prev.writable || typeof prev.set === "function") {
                if (!__vaStubbedGlobals.has(key)) {
                    __vaStubbedGlobals.set(key, { mode: "value", value: globalThis[key] });
                }
                globalThis[key] = value;
            } else {
                if (!__vaStubbedGlobals.has(key)) {
                    __vaStubbedGlobals.set(key, { mode: "descriptor", desc: prev });
                }
                Object.defineProperty(globalThis, key, {
                    value: value,
                    writable: true,
                    enumerable: true,
                    configurable: true
                });
            }
            return vi;
        },
        unstubAllGlobals: function() {
            __vaStubbedGlobals.forEach(function(entry, key) {
                if (!entry || entry.mode === "descriptor") {
                    if (entry && entry.desc) {
                        Object.defineProperty(globalThis, key, entry.desc);
                    } else {
                        delete globalThis[key];
                    }
                } else if (entry.mode === "value") {
                    globalThis[key] = entry.value;
                }
            });
            __vaStubbedGlobals.clear();
            return vi;
        },
        clearAllMocks: function() { for (var i = 0; i < __vaAllMocks.length; i++) __vaAllMocks[i].mockClear(); return vi; },
        resetAllMocks: function() { for (var i = 0; i < __vaAllMocks.length; i++) __vaAllMocks[i].mockReset(); return vi; },
        restoreAllMocks: function() { for (var i = 0; i < __vaAllMocks.length; i++) __vaAllMocks[i].mockRestore(); return vi; },
        useFakeTimers: function(config) {
            if (__vaActiveFakeClock) {
                __vaActiveFakeClock.uninstall();
                __vaActiveFakeClock = null;
            }
            if (!globalThis.__vibearborTestRuntime || typeof globalThis.__vibearborTestRuntime.createFakeTimers !== "function") {
                throw new Error("Fake timers runtime (__vibearborTestRuntime) is not loaded");
            }
            __vaActiveFakeClock = globalThis.__vibearborTestRuntime.createFakeTimers(globalThis).install(config);
            return vi;
        },
        useRealTimers: function() {
            if (__vaActiveFakeClock) {
                __vaActiveFakeClock.uninstall();
                __vaActiveFakeClock = null;
            }
            return vi;
        },
        advanceTimersByTime: function(ms) {
            __vaRequireFakeClock().tick(ms);
            return vi;
        },
        advanceTimersByTimeAsync: function(ms) {
            return __vaRequireFakeClock().tickAsync(ms).then(function() {
                if (typeof globalThis.__vaDrainMicrotasks === "function") globalThis.__vaDrainMicrotasks();
                return vi;
            });
        },
        runAllTimers: function() {
            __vaRequireFakeClock().runAll();
            return vi;
        },
        runAllTimersAsync: function() {
            return __vaRequireFakeClock().runAllAsync().then(function() {
                if (typeof globalThis.__vaDrainMicrotasks === "function") globalThis.__vaDrainMicrotasks();
                return vi;
            });
        },
        runOnlyPendingTimers: function() {
            __vaRequireFakeClock().runToLast();
            return vi;
        },
        runOnlyPendingTimersAsync: function() {
            return __vaRequireFakeClock().runToLastAsync().then(function() {
                if (typeof globalThis.__vaDrainMicrotasks === "function") globalThis.__vaDrainMicrotasks();
                return vi;
            });
        },
        setSystemTime: function(now) {
            var ts = now instanceof Date ? now.getTime() : now;
            if (__vaActiveFakeClock) {
                __vaActiveFakeClock.setSystemTime(ts);
            } else {
                vi.useFakeTimers({ now: ts });
            }
            return vi;
        },
        getTimerCount: function() {
            return __vaActiveFakeClock ? __vaActiveFakeClock.countTimers() : 0;
        },
        getRealSystemTime: function() {
            return Date.now();
        }
    };
    var jest = vi;

    // ---- Execution Plan Builder & Async Step / Concurrent Batch Driver ----
    var __vaPlan = [];
    var __vaHasSkippedOrFiltered = false;
    var __vaStepState = { settled: true, error: null };
    var __vaBatchState = [];

    function __vaHasSkippedOrFilteredTests() {
        return __vaHasSkippedOrFiltered;
    }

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
        __vaHasSkippedOrFiltered = false;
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

            var suiteSteps = [];
            for (var t = 0; t < suite.tests.length; t++) {
                var tc = suite.tests[t];
                var label = suite.fullName ? (suite.fullName + " > " + tc.name) : tc.name;
                if (!matchesPattern(label)) {
                    __vaHasSkippedOrFiltered = true;
                    continue;
                }
                var skipped = tc.skip || (hasOnly && !(suiteOnly || tc.only));
                if (skipped) __vaHasSkippedOrFiltered = true;
                suiteSteps.push({
                    kind: "test",
                    label: label,
                    skipped: skipped,
                    concurrent: Boolean(tc.concurrent),
                    fails: Boolean(tc.fails),
                    passTestCtx: Boolean(tc.passTestCtx),
                    suiteId: suite.id,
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
                        concurrent: false,
                        suiteId: suite.id,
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
                        concurrent: false,
                        suiteId: suite.id,
                        fn: suite.afterAll[aa]
                    });
                }
            }
        }

        visitSuite(__vaRootSuite, [], [], false);
        return __vaPlan.map(function(p) {
            return {
                index: p.index,
                kind: p.kind,
                label: p.label,
                skipped: p.skipped,
                concurrent: Boolean(p.concurrent),
                suiteId: p.suiteId || 0
            };
        });
    }

    function __vaFormatError(err) {
        if (!err) return "Unknown error";
        if (typeof err === "string") return err;
        if (err.message) return err.message;
        return String(err);
    }

    function __vaExecuteSinglePlanStep(step) {
        function runChain(fns, pos, arg) {
            if (pos >= fns.length) return Promise.resolve();
            return Promise.resolve().then(function() { return fns[pos](arg); }).then(function() {
                return runChain(fns, pos + 1, arg);
            });
        }

        if (step.kind !== "test") {
            return Promise.resolve().then(function() { return step.fn(); });
        }

        if (!step.concurrent) {
            __vaSetActiveTestName(step.label);
        }
        var testCtx = {
            task: { name: step.label },
            expect: null,
            onTestFinished: function(fn) {
                if (typeof fn === "function") testCtx.onFinishedHooks.push(fn);
            },
            onFinishedHooks: [],
            assertionsCount: 0,
            expectedAssertions: null,
            hasAssertionsRequired: false
        };
        testCtx.expect = __vaCreateExpect(step.label, testCtx);
        var prevCurrentCtx = __vaCurrentTestCtx;
        if (!step.concurrent) {
            __vaCurrentTestCtx = testCtx;
        }

        var capturedError = null;
        return runChain(step.beforeEach, 0)
            .then(function() {
                var prevCtx = __vaActiveTestContext;
                __vaActiveTestContext = testCtx;
                var res;
                try {
                    res = step.passTestCtx ? step.fn(testCtx) : step.fn();
                } catch (syncErr) {
                    if (__vaActiveTestContext === testCtx) {
                        __vaActiveTestContext = prevCtx;
                    }
                    return Promise.reject(syncErr);
                }
                if (__vaActiveTestContext === testCtx) {
                    __vaActiveTestContext = prevCtx;
                }
                return Promise.resolve(res);
            })
            .then(
                function() {
                    if (!step.fails) {
                        if (testCtx.expectedAssertions !== null && testCtx.assertionsCount !== testCtx.expectedAssertions) {
                            capturedError = new Error("Expected " + testCtx.expectedAssertions + " assertions, but received " + testCtx.assertionsCount);
                        } else if (testCtx.hasAssertionsRequired && testCtx.assertionsCount === 0) {
                            capturedError = new Error("Expected at least one assertion to be called, but received none");
                        }
                    }
                    if (!capturedError && step.fails) {
                        capturedError = new Error("Expected test marked with .fails to fail, but it passed");
                    }
                },
                function(err) {
                    if (!step.fails) {
                        capturedError = err;
                    }
                }
            )
            .then(function() {
                return runChain(step.afterEach, 0).catch(function(aeErr) {
                    if (!capturedError) capturedError = aeErr;
                });
            })
            .then(function() {
                var hooks = testCtx.onFinishedHooks.slice().reverse();
                return runChain(hooks, 0, { task: { name: step.label } }).catch(function(finErr) {
                    if (!capturedError) capturedError = finErr;
                });
            })
            .then(function() {
                if (__vaCurrentTestCtx === testCtx) {
                    __vaCurrentTestCtx = prevCurrentCtx;
                }
                if (capturedError) throw capturedError;
            });
    }

    function __vaStartPlanStep(idx) {
        var step = __vaPlan[idx];
        __vaStepState = { settled: false, error: null };
        __vaExecuteSinglePlanStep(step).then(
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

    function __vaStartPlanBatch(indices) {
        __vaBatchState = [];
        for (var i = 0; i < indices.length; i++) {
            (function(slot, planIdx) {
                var step = __vaPlan[planIdx];
                var startMs = Date.now();
                __vaBatchState[slot] = { settled: false, error: null, durationMs: 0 };
                __vaExecuteSinglePlanStep(step).then(
                    function() {
                        __vaBatchState[slot] = { settled: true, error: null, durationMs: Date.now() - startMs };
                    },
                    function(err) {
                        __vaBatchState[slot] = { settled: true, error: __vaFormatError(err), durationMs: Date.now() - startMs };
                    }
                );
            })(i, indices[i]);
        }
    }

    function __vaGetBatchState() {
        return __vaBatchState;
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
        before: beforeAll,
        after: afterAll,
        onTestFinished: onTestFinished,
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
        before: beforeAll,
        after: afterAll,
        onTestFinished: onTestFinished,
        vi: vi
    };

    var __vaJestGlobalsModule = {
        describe: describe,
        test: test,
        it: it,
        expect: expect,
        beforeAll: beforeAll,
        afterAll: afterAll,
        beforeEach: beforeEach,
        afterEach: afterEach,
        before: beforeAll,
        after: afterAll,
        jest: jest
    };

    var __vaNodeTestMock = {
        fn: function(impl) { return __vaMock(impl); },
        method: function(obj, prop) { return __vaSpyOn(obj, prop); },
        reset: function() { vi.resetAllMocks(); },
        restoreAll: function() { vi.restoreAllMocks(); }
    };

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
