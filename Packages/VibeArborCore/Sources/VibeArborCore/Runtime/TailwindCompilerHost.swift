import Darwin
import Foundation
import JavaScriptCore
import VibeArborContracts

/// Compilation output returned by `TailwindCompilerHost`.
public struct TailwindCompileResult: Sendable, Equatable {
    public let css: String
    public let version: String
    public let warnings: [String]
    public let durationMs: Double
    public let error: String?

    public init(
        css: String,
        version: String,
        warnings: [String] = [],
        durationMs: Double = 0,
        error: String? = nil
    ) {
        self.css = css
        self.version = version
        self.warnings = warnings
        self.durationMs = durationMs
        self.error = error
    }
}

/// Hosts Tailwind CSS v4 (primary) and lazy-loaded Tailwind CSS v3 inside dedicated `JavaScriptCore`
/// contexts executing strictly on one single-threaded `JSEventLoop` / `WorkerThread`.
public final class TailwindCompilerHost: @unchecked Sendable {
    private static let promiseTimeoutSeconds: TimeInterval = 5.0

    private struct FileStatSignature: Equatable {
        let mtimeNs: Int64
        let size: Int64
    }

    private struct V4CacheEntry {
        let entryCSSPath: String
        let projectRoot: String
        let entryStat: FileStatSignature
        let importedFiles: [String: FileStatSignature]
        let compilerInstance: JSValue
        var trackedCandidates: Set<String>
    }

    private final class PromiseBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _settled = false
        private var _value: JSValue?
        private var _error: String?

        var isSettled: Bool {
            lock.withLock { _settled }
        }

        func resolve(_ value: JSValue?) {
            lock.withLock {
                guard !_settled else { return }
                _value = value
                _settled = true
            }
        }

        func reject(_ message: String) {
            lock.withLock {
                guard !_settled else { return }
                _error = message
                _settled = true
            }
        }

        func snapshot() -> (settled: Bool, value: JSValue?, error: String?) {
            lock.withLock { (_settled, _value, _error) }
        }
    }

    private let assetsDirectoryURL: URL?
    private let moduleCompiler: any JSModuleCompiling
    private let candidateScanner: any TailwindCandidateScanning
    private let compileLock = NSLock()
    private let eventLoop: JSEventLoop

    // Accessed strictly on `eventLoop`'s dedicated `WorkerThread`
    private var v4Context: JSContext?
    private var v4Version: String = "4.x"
    private var v4Cache: V4CacheEntry?
    private var v3Context: JSContext?
    private var v3Version: String = "3.x"

    public init(
        assetsDirectoryURL: URL? = Bundle.main.url(forResource: "BunRuntime", withExtension: nil),
        moduleCompiler: any JSModuleCompiling = NoOpJSModuleCompiler(),
        candidateScanner: any TailwindCandidateScanning = NoOpTailwindCandidateScanner()
    ) {
        self.assetsDirectoryURL = assetsDirectoryURL
        self.moduleCompiler = moduleCompiler
        self.candidateScanner = candidateScanner
        self.eventLoop = JSEventLoop(urlSession: NpmInstaller.makeDefaultURLSession())
    }

    deinit {
        evictCaches()
        eventLoop.stop()
    }

    /// Test/diagnostic helper reflecting whether the v4 and/or v3 `JSContext`s are currently resident.
    internal var loadedContextState: (v4Loaded: Bool, v3Loaded: Bool) {
        compileLock.lock()
        defer { compileLock.unlock() }
        return eventLoop.performSync {
            (self.v4Context != nil, self.v3Context != nil)
        } ?? (false, false)
    }

    /// Immediately releases both Tailwind v4 and v3 `JSContext`s and cached compilers on memory pressure.
    public func evictCaches() {
        compileLock.lock()
        defer { compileLock.unlock() }

        eventLoop.performSync {
            autoreleasepool {
                self.v4Cache = nil
                if let ctx = self.v4Context {
                    ctx.exceptionHandler = nil
                    let ref = ctx.jsGlobalContextRef
                    self.v4Context = nil
                    if let ref {
                        JSGarbageCollect(ref)
                    }
                }
                if let ctx = self.v3Context {
                    ctx.exceptionHandler = nil
                    let ref = ctx.jsGlobalContextRef
                    self.v3Context = nil
                    if let ref {
                        JSGarbageCollect(ref)
                    }
                }
                self.eventLoop.setActiveContext(nil)
            }
        }
    }

    /// Compiles a project stylesheet using Tailwind v4 (or lazy-loaded Tailwind v3 if `@tailwind` directives are present).
    public func compileStylesheet(
        entryCSSPath: String,
        projectRoot: String,
        workspaceRoots: [String] = [],
        changedPaths: [String]? = nil
    ) -> TailwindCompileResult {
        let startNs = JSEventLoop.monotonicNowNs()
        compileLock.lock()
        defer { compileLock.unlock() }

        let normalizedProjectRoot = (try? SandboxPolicy.normalize(projectRoot)) ?? projectRoot
        var allowedPolicies: [SandboxPolicy] = [SandboxPolicy(sandboxRoot: normalizedProjectRoot)]
        for wsRoot in workspaceRoots where !wsRoot.isEmpty {
            let norm = (try? SandboxPolicy.normalize(wsRoot)) ?? wsRoot
            if norm != normalizedProjectRoot {
                allowedPolicies.append(SandboxPolicy(sandboxRoot: norm))
            }
        }

        let resolvedEntryPath: String
        switch Self.resolveAllowedPath(entryCSSPath, relativeTo: normalizedProjectRoot, allowedPolicies: allowedPolicies) {
        case let .success(path):
            resolvedEntryPath = path
        case let .failure(err):
            return TailwindCompileResult(
                css: "",
                version: "unknown",
                warnings: [],
                durationMs: Self.elapsedMs(since: startNs),
                error: err.localizedDescription
            )
        }

        guard let rawEntryCSS = try? String(contentsOfFile: resolvedEntryPath, encoding: .utf8) else {
            return TailwindCompileResult(
                css: "",
                version: "unknown",
                warnings: [],
                durationMs: Self.elapsedMs(since: startNs),
                error: "Unable to read stylesheet at '\(resolvedEntryPath)'"
            )
        }

        if Self.containsTailwindV3Directives(rawEntryCSS) {
            return compileV3(
                rawEntryCSS: rawEntryCSS,
                resolvedEntryPath: resolvedEntryPath,
                projectRoot: normalizedProjectRoot,
                allowedPolicies: allowedPolicies,
                startNs: startNs
            )
        }

        return compileV4(
            rawEntryCSS: rawEntryCSS,
            resolvedEntryPath: resolvedEntryPath,
            projectRoot: normalizedProjectRoot,
            allowedPolicies: allowedPolicies,
            changedPaths: changedPaths,
            startNs: startNs
        )
    }

    /// Wraps compiled CSS as a Vite-compatible ES module injecting/updating `<style data-vite-dev-id="...">`
    /// with an `import.meta.hot` accept stub.
    public func wrapAsViteCSSModule(css: String, urlPath: String) -> String {
        let encodedID = Self.jsonStringLiteral(urlPath) ?? "\"\""
        let encodedCSS = Self.jsonStringLiteral(css) ?? "\"\""
        return """
        const __vite__id = \(encodedID);
        const __vite__css = \(encodedCSS);
        (function() {
          if (typeof document !== "undefined") {
            const existing = document.querySelectorAll("style[data-vite-dev-id]");
            let styleEl = null;
            for (let i = 0; i < existing.length; i++) {
              if (existing[i].getAttribute("data-vite-dev-id") === __vite__id) {
                styleEl = existing[i];
                break;
              }
            }
            if (!styleEl) {
              styleEl = document.createElement("style");
              styleEl.setAttribute("type", "text/css");
              styleEl.setAttribute("data-vite-dev-id", __vite__id);
              (document.head || document.documentElement).appendChild(styleEl);
            }
            styleEl.textContent = __vite__css;
          }
        })();
        if (import.meta.hot) {
          import.meta.hot.accept();
        }
        export default __vite__css;
        """
    }

    // MARK: - Tailwind v4 Compilation

    private func compileV4(
        rawEntryCSS: String,
        resolvedEntryPath: String,
        projectRoot: String,
        allowedPolicies: [SandboxPolicy],
        changedPaths: [String]?,
        startNs: UInt64
    ) -> TailwindCompileResult {
        guard let entryStat = Self.fileStatSignature(atPath: resolvedEntryPath) else {
            return TailwindCompileResult(
                css: "",
                version: v4Version,
                durationMs: Self.elapsedMs(since: startNs),
                error: "Unable to stat stylesheet at '\(resolvedEntryPath)'"
            )
        }

        let ensureResult: Result<String, Error> = eventLoop.performSync {
            self.ensureV4ContextLoaded()
        } ?? .failure(CompilerHostError.eventLoopStopped)

        switch ensureResult {
        case let .success(loadedVersion):
            v4Version = loadedVersion
        case let .failure(err):
            return TailwindCompileResult(
                css: "",
                version: v4Version,
                durationMs: Self.elapsedMs(since: startNs),
                error: err.localizedDescription
            )
        }

        let canConsiderCached: Bool = eventLoop.performSync {
            guard let cache = self.v4Cache,
                  cache.entryCSSPath == resolvedEntryPath,
                  cache.projectRoot == projectRoot,
                  cache.entryStat == entryStat
            else {
                return false
            }
            for (importedPath, prevStat) in cache.importedFiles {
                guard let currentStat = Self.fileStatSignature(atPath: importedPath),
                      currentStat == prevStat
                else {
                    return false
                }
            }
            if let changedPaths {
                for rawChanged in changedPaths {
                    let normChanged = (try? SandboxPolicy.normalize(
                        (rawChanged as NSString).isAbsolutePath
                            ? rawChanged
                            : (projectRoot as NSString).appendingPathComponent(rawChanged)
                    )) ?? rawChanged
                    if normChanged == resolvedEntryPath || cache.importedFiles[normChanged] != nil {
                        return false
                    }
                    if normChanged.lowercased().hasSuffix(".css") {
                        return false
                    }
                }
            }
            return true
        } ?? false

        if canConsiderCached {
            let scanned = candidateScanner.scanCandidates(rootPath: projectRoot, changedPaths: changedPaths ?? [])
            let isFullScan = (changedPaths == nil || changedPaths?.isEmpty == true)

            let cachedBuildOutcome: (usedCache: Bool, css: String?, error: String?) = eventLoop.performSync {
                guard var cache = self.v4Cache,
                      let ctx = self.v4Context
                else {
                    return (false, nil, nil)
                }

                if isFullScan {
                    let newSet = Set(scanned)
                    // Tailwind v4 build() is additive; recreate compiler if candidate set shrank or dropped tokens.
                    if newSet.count < cache.trackedCandidates.count || !cache.trackedCandidates.isSubset(of: newSet) {
                        self.v4Cache = nil
                        return (false, nil, nil)
                    }
                    cache.trackedCandidates = newSet
                } else {
                    cache.trackedCandidates.formUnion(scanned)
                }
                self.v4Cache = cache

                var jsException: String?
                ctx.exceptionHandler = { _, exc in
                    jsException = exc?.toString() ?? "Tailwind v4 incremental build error"
                }
                defer { ctx.exceptionHandler = nil }

                let builtVal = cache.compilerInstance.invokeMethod("buildIncremental", withArguments: [scanned])
                if let jsException {
                    return (true, nil, jsException)
                }
                guard let builtVal, builtVal.isString, let cssOut = builtVal.toString() else {
                    return (true, nil, "Tailwind v4 buildIncremental() returned non-string result")
                }
                return (true, cssOut, nil)
            } ?? (false, nil, "Event loop stopped")

            if cachedBuildOutcome.usedCache {
                if let err = cachedBuildOutcome.error {
                    return TailwindCompileResult(
                        css: "",
                        version: v4Version,
                        durationMs: Self.elapsedMs(since: startNs),
                        error: err
                    )
                }
                return TailwindCompileResult(
                    css: cachedBuildOutcome.css ?? "",
                    version: v4Version,
                    warnings: [],
                    durationMs: Self.elapsedMs(since: startNs)
                )
            }
        }

        // Cold build or recreated compiler: always scan full project candidates.
        let fullCandidates = candidateScanner.scanCandidates(rootPath: projectRoot, changedPaths: [])
        let entryDir = (resolvedEntryPath as NSString).deletingLastPathComponent
        let rewrittenEntryCSS = Self.rewriteCSSAssetURLs(
            rawEntryCSS,
            cssFileDirectory: entryDir,
            allowedPolicies: allowedPolicies
        )

        var warnings: [String] = []
        let importedTracker = ImportedStylesheetTracker()

        let createBox = PromiseBox()
        var syncError: String?

        eventLoop.performSync {
            guard let ctx = self.v4Context else {
                syncError = "Tailwind v4 JSContext unavailable"
                return
            }
            self.eventLoop.setActiveContext(ctx)

            var captureError: String?
            ctx.exceptionHandler = { _, exc in
                captureError = exc?.toString() ?? "Tailwind v4 createCompiler error"
            }

            let loadStylesheetBlock = self.makeLoadStylesheetBlock(
                in: ctx,
                projectRoot: projectRoot,
                defaultBaseDir: entryDir,
                allowedPolicies: allowedPolicies,
                tracker: importedTracker
            )
            let loadModuleBlock = self.makeLoadModuleBlock(
                in: ctx,
                projectRoot: projectRoot,
                defaultBaseDir: entryDir,
                allowedPolicies: allowedPolicies
            )

            guard let api = ctx.objectForKeyedSubscript("__vibearborTailwindV4"),
                  !api.isUndefined,
                  let createFn = api.objectForKeyedSubscript("createCompiler"),
                  !createFn.isUndefined
            else {
                ctx.exceptionHandler = nil
                syncError = "globalThis.__vibearborTailwindV4.createCompiler is missing"
                return
            }

            let options: [String: Any] = [
                "base": entryDir,
                "from": resolvedEntryPath,
            ]

            let promise = createFn.call(withArguments: [
                rewrittenEntryCSS,
                unsafeBitCast(loadStylesheetBlock, to: AnyObject.self),
                unsafeBitCast(loadModuleBlock, to: AnyObject.self),
                options,
            ])

            if let captureError {
                ctx.exceptionHandler = nil
                syncError = captureError
                return
            }

            guard let promise, !promise.isUndefined, !promise.isNull else {
                ctx.exceptionHandler = nil
                syncError = "createCompiler did not return a Promise"
                return
            }

            self.attachPromiseListeners(promise: promise, in: ctx, box: createBox)
            if let captureError {
                ctx.exceptionHandler = nil
                syncError = captureError
                return
            }
            ctx.exceptionHandler = nil
        }

        if let syncError {
            return TailwindCompileResult(
                css: "",
                version: v4Version,
                warnings: warnings,
                durationMs: Self.elapsedMs(since: startNs),
                error: syncError
            )
        }

        if !createBox.isSettled {
            eventLoop.incrementPendingAsync()
            let drainOutcome = eventLoop.drainUntilIdle(timeout: Self.promiseTimeoutSeconds) {
                createBox.isSettled
            }
            eventLoop.decrementPendingAsync()

            if !createBox.isSettled {
                let reason = drainOutcome == .timedOut
                    ? "Tailwind v4 createCompiler timed out after \(Int(Self.promiseTimeoutSeconds))s"
                    : "Tailwind v4 createCompiler did not settle"
                return TailwindCompileResult(
                    css: "",
                    version: v4Version,
                    warnings: warnings,
                    durationMs: Self.elapsedMs(since: startNs),
                    error: reason
                )
            }
        }

        let createSnapshot = createBox.snapshot()
        if let err = createSnapshot.error {
            return TailwindCompileResult(
                css: "",
                version: v4Version,
                warnings: warnings,
                durationMs: Self.elapsedMs(since: startNs),
                error: err
            )
        }

        guard let compilerInstance = createSnapshot.value,
              !compilerInstance.isUndefined,
              !compilerInstance.isNull
        else {
            return TailwindCompileResult(
                css: "",
                version: v4Version,
                warnings: warnings,
                durationMs: Self.elapsedMs(since: startNs),
                error: "Tailwind v4 createCompiler resolved to null/undefined"
            )
        }

        let buildResult: (css: String?, error: String?) = eventLoop.performSync {
            guard let ctx = self.v4Context else {
                return (nil, "Tailwind v4 JSContext unavailable")
            }
            var buildError: String?
            ctx.exceptionHandler = { _, exc in
                buildError = exc?.toString() ?? "Tailwind v4 build error"
            }
            defer { ctx.exceptionHandler = nil }

            let built = compilerInstance.invokeMethod("build", withArguments: [fullCandidates])
            if let buildError {
                return (nil, buildError)
            }
            guard let built, built.isString, let cssOut = built.toString() else {
                return (nil, "Tailwind v4 build() returned non-string result")
            }

            self.v4Cache = V4CacheEntry(
                entryCSSPath: resolvedEntryPath,
                projectRoot: projectRoot,
                entryStat: entryStat,
                importedFiles: importedTracker.snapshot(),
                compilerInstance: compilerInstance,
                trackedCandidates: Set(fullCandidates)
            )
            return (cssOut, nil)
        } ?? (nil, "Event loop stopped")

        warnings.append(contentsOf: importedTracker.warningsSnapshot())

        if let err = buildResult.error {
            return TailwindCompileResult(
                css: "",
                version: v4Version,
                warnings: warnings,
                durationMs: Self.elapsedMs(since: startNs),
                error: err
            )
        }

        return TailwindCompileResult(
            css: buildResult.css ?? "",
            version: v4Version,
            warnings: warnings,
            durationMs: Self.elapsedMs(since: startNs)
        )
    }

    // MARK: - Tailwind v3 Compilation (Lazy Context)

    private func compileV3(
        rawEntryCSS: String,
        resolvedEntryPath: String,
        projectRoot: String,
        allowedPolicies: [SandboxPolicy],
        startNs: UInt64
    ) -> TailwindCompileResult {
        let ensureResult: Result<String, Error> = eventLoop.performSync {
            self.ensureV3ContextLoaded()
        } ?? .failure(CompilerHostError.eventLoopStopped)

        switch ensureResult {
        case let .success(loadedVersion):
            v3Version = loadedVersion
        case let .failure(err):
            return TailwindCompileResult(
                css: "",
                version: v3Version,
                durationMs: Self.elapsedMs(since: startNs),
                error: err.localizedDescription
            )
        }

        // Tailwind v3 compilation is stateless and requires full project candidates.
        let fullCandidates = candidateScanner.scanCandidates(rootPath: projectRoot, changedPaths: [])
        let entryDir = (resolvedEntryPath as NSString).deletingLastPathComponent
        let rewrittenEntryCSS = Self.rewriteCSSAssetURLs(
            rawEntryCSS,
            cssFileDirectory: entryDir,
            allowedPolicies: allowedPolicies
        )

        var warnings: [String] = []
        let importedTracker = ImportedStylesheetTracker()
        let configSource = loadTailwindConfigSource(
            projectRoot: projectRoot,
            entryDir: entryDir,
            allowedPolicies: allowedPolicies,
            warnings: &warnings
        )

        let compileBox = PromiseBox()
        var syncError: String?

        eventLoop.performSync {
            guard let ctx = self.v3Context else {
                syncError = "Tailwind v3 JSContext unavailable"
                return
            }
            self.eventLoop.setActiveContext(ctx)

            var captureError: String?
            ctx.exceptionHandler = { _, exc in
                captureError = exc?.toString() ?? "Tailwind v3 compile error"
            }

            let loadStylesheetBlock = self.makeLoadStylesheetBlock(
                in: ctx,
                projectRoot: projectRoot,
                defaultBaseDir: entryDir,
                allowedPolicies: allowedPolicies,
                tracker: importedTracker
            )

            var evaluatedConfig: JSValue?
            if let configSource {
                evaluatedConfig = self.evaluateTailwindConfig(
                    source: configSource.source,
                    filename: configSource.path,
                    in: ctx,
                    warnings: &warnings
                )
            }

            guard let api = ctx.objectForKeyedSubscript("__vibearborTailwindV3"),
                  !api.isUndefined,
                  let compileFn = api.objectForKeyedSubscript("compile"),
                  !compileFn.isUndefined
            else {
                ctx.exceptionHandler = nil
                syncError = "globalThis.__vibearborTailwindV3.compile is missing"
                return
            }

            guard let optionsObj = JSValue(newObjectIn: ctx) else {
                ctx.exceptionHandler = nil
                syncError = "Failed to allocate options object for Tailwind v3"
                return
            }
            optionsObj.setObject(rewrittenEntryCSS, forKeyedSubscript: "css" as NSString)
            optionsObj.setObject(fullCandidates, forKeyedSubscript: "candidates" as NSString)
            optionsObj.setObject(resolvedEntryPath, forKeyedSubscript: "from" as NSString)
            optionsObj.setObject(unsafeBitCast(loadStylesheetBlock, to: AnyObject.self), forKeyedSubscript: "loadStylesheet" as NSString)
            if let evaluatedConfig, !evaluatedConfig.isUndefined, !evaluatedConfig.isNull {
                optionsObj.setObject(evaluatedConfig, forKeyedSubscript: "config" as NSString)
            }

            let promise = compileFn.call(withArguments: [optionsObj])
            if let captureError {
                ctx.exceptionHandler = nil
                syncError = captureError
                return
            }

            guard let promise, !promise.isUndefined, !promise.isNull else {
                ctx.exceptionHandler = nil
                syncError = "Tailwind v3 compile() did not return a Promise"
                return
            }

            self.attachPromiseListeners(promise: promise, in: ctx, box: compileBox)
            if let captureError {
                ctx.exceptionHandler = nil
                syncError = captureError
                return
            }
            ctx.exceptionHandler = nil
        }

        if let syncError {
            return TailwindCompileResult(
                css: "",
                version: v3Version,
                warnings: warnings,
                durationMs: Self.elapsedMs(since: startNs),
                error: syncError
            )
        }

        if !compileBox.isSettled {
            eventLoop.incrementPendingAsync()
            let drainOutcome = eventLoop.drainUntilIdle(timeout: Self.promiseTimeoutSeconds) {
                compileBox.isSettled
            }
            eventLoop.decrementPendingAsync()

            if !compileBox.isSettled {
                let reason = drainOutcome == .timedOut
                    ? "Tailwind v3 compile timed out after \(Int(Self.promiseTimeoutSeconds))s"
                    : "Tailwind v3 compile did not settle"
                return TailwindCompileResult(
                    css: "",
                    version: v3Version,
                    warnings: warnings,
                    durationMs: Self.elapsedMs(since: startNs),
                    error: reason
                )
            }
        }

        let snap = compileBox.snapshot()
        warnings.append(contentsOf: importedTracker.warningsSnapshot())

        if let err = snap.error {
            return TailwindCompileResult(
                css: "",
                version: v3Version,
                warnings: warnings,
                durationMs: Self.elapsedMs(since: startNs),
                error: err
            )
        }

        guard let cssVal = snap.value, cssVal.isString, let cssOut = cssVal.toString() else {
            return TailwindCompileResult(
                css: "",
                version: v3Version,
                warnings: warnings,
                durationMs: Self.elapsedMs(since: startNs),
                error: "Tailwind v3 compile() resolved to non-string result"
            )
        }

        return TailwindCompileResult(
            css: cssOut,
            version: v3Version,
            warnings: warnings,
            durationMs: Self.elapsedMs(since: startNs)
        )
    }

    // MARK: - Context Initialization (Worker Thread Only)

    private func ensureV4ContextLoaded() -> Result<String, Error> {
        if let existing = v4Context {
            let ver = existing.objectForKeyedSubscript("__vibearborTailwindV4")?
                .objectForKeyedSubscript("version")?.toString() ?? v4Version
            return .success(ver)
        }

        guard let assetURL = assetsDirectoryURL?.appendingPathComponent("tailwind-v4-compiler.js"),
              FileManager.default.fileExists(atPath: assetURL.path),
              let source = try? String(contentsOf: assetURL, encoding: .utf8)
        else {
            return .failure(CompilerHostError.missingAsset("tailwind-v4-compiler.js"))
        }

        guard let ctx = JSContext() else {
            return .failure(CompilerHostError.contextCreationFailed("Tailwind v4"))
        }

        eventLoop.installStandaloneGlobals(on: ctx)

        var evalError: String?
        ctx.exceptionHandler = { _, exc in
            evalError = exc?.toString() ?? "Unknown evaluation error"
        }
        _ = ctx.evaluateScript(source, withSourceURL: assetURL)
        ctx.exceptionHandler = nil

        if let evalError {
            return .failure(CompilerHostError.evaluationFailed("tailwind-v4-compiler.js: \(evalError)"))
        }

        guard let api = ctx.objectForKeyedSubscript("__vibearborTailwindV4"),
              !api.isUndefined,
              !(api.objectForKeyedSubscript("createCompiler")?.isUndefined ?? true)
        else {
            return .failure(CompilerHostError.evaluationFailed("tailwind-v4-compiler.js did not register __vibearborTailwindV4.createCompiler"))
        }

        let ver = api.objectForKeyedSubscript("version")?.toString() ?? "4.x"
        self.v4Context = ctx
        self.v4Version = ver
        return .success(ver)
    }

    private func ensureV3ContextLoaded() -> Result<String, Error> {
        if let existing = v3Context {
            let ver = existing.objectForKeyedSubscript("__vibearborTailwindV3")?
                .objectForKeyedSubscript("version")?.toString() ?? v3Version
            return .success(ver)
        }

        guard let assetURL = assetsDirectoryURL?.appendingPathComponent("tailwind-v3-compiler.js"),
              FileManager.default.fileExists(atPath: assetURL.path),
              let source = try? String(contentsOf: assetURL, encoding: .utf8)
        else {
            return .failure(CompilerHostError.missingAsset("tailwind-v3-compiler.js"))
        }

        guard let ctx = JSContext() else {
            return .failure(CompilerHostError.contextCreationFailed("Tailwind v3"))
        }

        eventLoop.installStandaloneGlobals(on: ctx)

        var evalError: String?
        ctx.exceptionHandler = { _, exc in
            evalError = exc?.toString() ?? "Unknown evaluation error"
        }
        _ = ctx.evaluateScript(source, withSourceURL: assetURL)
        ctx.exceptionHandler = nil

        if let evalError {
            return .failure(CompilerHostError.evaluationFailed("tailwind-v3-compiler.js: \(evalError)"))
        }

        guard let api = ctx.objectForKeyedSubscript("__vibearborTailwindV3"),
              !api.isUndefined,
              !(api.objectForKeyedSubscript("compile")?.isUndefined ?? true)
        else {
            return .failure(CompilerHostError.evaluationFailed("tailwind-v3-compiler.js did not register __vibearborTailwindV3.compile"))
        }

        let ver = api.objectForKeyedSubscript("version")?.toString() ?? "3.x"
        self.v3Context = ctx
        self.v3Version = ver
        return .success(ver)
    }

    // MARK: - Promise Helper (Worker Thread Only)

    private func attachPromiseListeners(promise: JSValue, in ctx: JSContext, box: PromiseBox) {
        let onResolve: @convention(block) (JSValue) -> Void = { [weak self] value in
            box.resolve(value)
            self?.eventLoop.signalWakeup()
        }
        let onReject: @convention(block) (JSValue) -> Void = { [weak self] errVal in
            let msg: String
            if let stack = errVal.objectForKeyedSubscript("stack")?.toString(),
               !stack.isEmpty, stack != "undefined"
            {
                msg = "\(errVal.toString() ?? "Promise rejected")\n\(stack)"
            } else {
                msg = errVal.toString() ?? "Promise rejected"
            }
            box.reject(msg)
            self?.eventLoop.signalWakeup()
        }

        let attachScript = """
        (function(p, onResolve, onReject) {
            Promise.resolve(p).then(onResolve, onReject);
        })
        """
        if let attachFn = ctx.evaluateScript(attachScript) {
            _ = attachFn.call(withArguments: [
                promise,
                unsafeBitCast(onResolve, to: AnyObject.self),
                unsafeBitCast(onReject, to: AnyObject.self),
            ])
        } else {
            box.reject("Failed to attach Promise listeners")
        }
    }

    // MARK: - Stylesheet & Module Host Callbacks

    private func makeLoadStylesheetBlock(
        in ctx: JSContext,
        projectRoot: String,
        defaultBaseDir: String,
        allowedPolicies: [SandboxPolicy],
        tracker: ImportedStylesheetTracker
    ) -> @convention(block) (String, String) -> Any? {
        return { [weak self, weak ctx] rawID, rawBase in
            guard let self, let ctx else { return nil }
            let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)

            if Self.containsDeniedPathPattern(id) || Self.containsDeniedPathPattern(base) {
                ctx.exception = JSValue(
                    newErrorFromMessage: "sandbox error: access to denied path '\(id)' is forbidden",
                    in: ctx
                )
                return nil
            }

            let normalizedBase = base.replacingOccurrences(of: "\\", with: "/")
            if id == "tailwindcss"
                || id.hasPrefix("tailwindcss/")
                || normalizedBase == "tailwindcss"
                || normalizedBase.hasSuffix("/tailwindcss")
                || normalizedBase.hasSuffix("/tailwindcss/")
            {
                return nil
            }

            let baseDir: String
            if base.isEmpty || base == "/" {
                baseDir = defaultBaseDir
            } else if case let .success(safeBase) = Self.resolveAllowedPath(base, relativeTo: projectRoot, allowedPolicies: allowedPolicies) {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: safeBase, isDirectory: &isDir), !isDir.boolValue {
                    baseDir = (safeBase as NSString).deletingLastPathComponent
                } else {
                    baseDir = safeBase
                }
            } else {
                ctx.exception = JSValue(
                    newErrorFromMessage: "sandbox error: base path '\(base)' is outside allowed workspace",
                    in: ctx
                )
                return nil
            }

            let resolvedPath: String?
            if id.hasPrefix("./") || id.hasPrefix("../") || id.hasPrefix("/") {
                switch Self.resolveRelativeStylesheet(id, baseDir: baseDir, allowedPolicies: allowedPolicies) {
                case let .success(path):
                    resolvedPath = path
                case let .failure(err):
                    ctx.exception = JSValue(newErrorFromMessage: err.localizedDescription, in: ctx)
                    return nil
                }
            } else {
                let fromFile = (baseDir as NSString).appendingPathComponent("index.css")
                let compilerResolved = self.moduleCompiler.resolve(
                    specifier: id,
                    fromFile: fromFile,
                    options: JSResolveOptions(
                        conditions: ["style", "default"],
                        mainFields: ["style", "main"],
                        extensions: [".css"]
                    )
                )
                let candidate = compilerResolved ?? Self.resolveNodeModulesCSS(
                    specifier: id,
                    fromDir: baseDir,
                    allowedPolicies: allowedPolicies
                )
                guard let candidate else {
                    return nil
                }
                switch Self.resolveAllowedPath(candidate, relativeTo: baseDir, allowedPolicies: allowedPolicies) {
                case let .success(safePath):
                    resolvedPath = safePath
                case let .failure(err):
                    ctx.exception = JSValue(newErrorFromMessage: err.localizedDescription, in: ctx)
                    return nil
                }
            }

            guard let resolvedPath,
                  let content = try? String(contentsOfFile: resolvedPath, encoding: .utf8)
            else {
                return nil
            }

            if let statSig = Self.fileStatSignature(atPath: resolvedPath) {
                tracker.recordImportedFile(path: resolvedPath, stat: statSig)
            }

            let cssDir = (resolvedPath as NSString).deletingLastPathComponent
            let rewritten = Self.rewriteCSSAssetURLs(
                content,
                cssFileDirectory: cssDir,
                allowedPolicies: allowedPolicies
            )
            return [
                "path": resolvedPath,
                "base": cssDir,
                "content": rewritten,
            ]
        }
    }

    private func makeLoadModuleBlock(
        in ctx: JSContext,
        projectRoot: String,
        defaultBaseDir: String,
        allowedPolicies: [SandboxPolicy]
    ) -> @convention(block) (String, String, String) -> Any? {
        return { [weak self, weak ctx] rawID, rawBase, _ in
            guard let self, let ctx else { return nil }
            let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)

            if Self.containsDeniedPathPattern(id) || Self.containsDeniedPathPattern(base) {
                ctx.exception = JSValue(
                    newErrorFromMessage: "sandbox error: access to denied module '\(id)' is forbidden",
                    in: ctx
                )
                return nil
            }

            let baseDir: String
            if base.isEmpty || base == "/" {
                baseDir = defaultBaseDir
            } else if case let .success(safeBase) = Self.resolveAllowedPath(base, relativeTo: projectRoot, allowedPolicies: allowedPolicies) {
                baseDir = safeBase
            } else {
                ctx.exception = JSValue(
                    newErrorFromMessage: "sandbox error: base path '\(base)' is outside allowed workspace",
                    in: ctx
                )
                return nil
            }

            guard let safePath = self.resolveModuleFilePath(
                specifier: id,
                fromDir: baseDir,
                allowedPolicies: allowedPolicies,
                in: ctx,
                throwIfMissing: true
            ) else {
                return nil
            }

            let evalState = CJSModuleEvalState()
            guard let finalExports = self.evaluateSandboxedCJSModule(
                at: safePath,
                in: ctx,
                allowedPolicies: allowedPolicies,
                state: evalState
            ) else {
                return nil
            }

            let unwrapped = finalExports.objectForKeyedSubscript("default")
            let exportedModule = (unwrapped != nil && !unwrapped!.isUndefined) ? unwrapped! : finalExports
            let moduleDir = (safePath as NSString).deletingLastPathComponent

            return [
                "path": safePath,
                "base": moduleDir,
                "module": exportedModule,
            ]
        }
    }

    private final class CJSModuleEvalState {
        var visited: Set<String> = []
        var cache: [String: JSValue] = [:]
    }

    private func resolveModuleFilePath(
        specifier id: String,
        fromDir baseDir: String,
        allowedPolicies: [SandboxPolicy],
        in ctx: JSContext,
        throwIfMissing: Bool
    ) -> String? {
        if Self.containsDeniedPathPattern(id) {
            ctx.exception = JSValue(
                newErrorFromMessage: "sandbox error: access to denied module '\(id)' is forbidden",
                in: ctx
            )
            return nil
        }

        let resolvedCandidate: String?
        if id.hasPrefix("./") || id.hasPrefix("../") || id.hasPrefix("/") {
            let rawTarget = (id as NSString).isAbsolutePath
                ? id
                : (baseDir as NSString).appendingPathComponent(id)
            resolvedCandidate = Self.probeScriptFile(at: rawTarget) ?? rawTarget
        } else {
            let fromFile = (baseDir as NSString).appendingPathComponent("index.css")
            resolvedCandidate = moduleCompiler.resolve(
                specifier: id,
                fromFile: fromFile,
                options: JSResolveOptions(
                    conditions: ["node", "import", "require", "default"],
                    mainFields: ["main", "module"],
                    extensions: [".ts", ".js", ".mjs", ".cjs"]
                )
            )
        }

        guard let resolvedCandidate else {
            if throwIfMissing {
                ctx.exception = JSValue(
                    newErrorFromMessage: "Unable to resolve Tailwind module '\(id)' from '\(baseDir)'",
                    in: ctx
                )
            }
            return nil
        }

        switch Self.resolveAllowedPath(resolvedCandidate, relativeTo: baseDir, allowedPolicies: allowedPolicies) {
        case let .success(safePath):
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: safePath, isDirectory: &isDir), !isDir.boolValue {
                return safePath
            }
            if throwIfMissing {
                ctx.exception = JSValue(
                    newErrorFromMessage: "Unable to resolve Tailwind module '\(id)' from '\(baseDir)'",
                    in: ctx
                )
            }
            return nil
        case let .failure(err):
            ctx.exception = JSValue(newErrorFromMessage: err.localizedDescription, in: ctx)
            return nil
        }
    }

    private func evaluateSandboxedCJSModule(
        at safePath: String,
        in ctx: JSContext,
        allowedPolicies: [SandboxPolicy],
        state: CJSModuleEvalState
    ) -> JSValue? {
        if let cached = state.cache[safePath] {
            return cached
        }
        if state.visited.contains(safePath) {
            return state.cache[safePath] ?? JSValue(newObjectIn: ctx)
        }

        guard let source = try? String(contentsOfFile: safePath, encoding: .utf8) else {
            ctx.exception = JSValue(newErrorFromMessage: "Unable to read module '\(safePath)'", in: ctx)
            return nil
        }

        let transformOut = moduleCompiler.transform(
            source: source,
            filename: safePath,
            mode: .workerCJS,
            jsxRuntime: nil,
            defineJSON: nil
        )
        guard transformOut.exitCode == 0 else {
            ctx.exception = JSValue(
                newErrorFromMessage: transformOut.error ?? "Failed to transpile '\(safePath)'",
                in: ctx
            )
            return nil
        }

        let moduleDir = (safePath as NSString).deletingLastPathComponent
        let wrapped = "(function(exports, require, module, __filename, __dirname) {\n\(transformOut.code)\n})"
        guard let fn = ctx.evaluateScript(wrapped, withSourceURL: URL(fileURLWithPath: safePath)),
              let moduleObj = JSValue(newObjectIn: ctx),
              let exportsObj = JSValue(newObjectIn: ctx)
        else {
            ctx.exception = JSValue(newErrorFromMessage: "Failed to evaluate module '\(safePath)'", in: ctx)
            return nil
        }

        state.visited.insert(safePath)
        state.cache[safePath] = exportsObj
        moduleObj.setObject(exportsObj, forKeyedSubscript: "exports" as NSString)

        let sandboxedRequire: @convention(block) (String) -> Any = { [weak self, weak ctx] rawReqID in
            guard let self, let ctx else { return [:] }
            let reqID = rawReqID.trimmingCharacters(in: .whitespacesAndNewlines)
            if Self.containsDeniedPathPattern(reqID) {
                ctx.exception = JSValue(
                    newErrorFromMessage: "sandbox error: access to denied module '\(reqID)' is forbidden",
                    in: ctx
                )
                return JSValue(undefinedIn: ctx) as Any
            }

            let isPathSpecifier = reqID.hasPrefix("./") || reqID.hasPrefix("../") || reqID.hasPrefix("/")
            if isPathSpecifier {
                guard let reqPath = self.resolveModuleFilePath(
                    specifier: reqID,
                    fromDir: moduleDir,
                    allowedPolicies: allowedPolicies,
                    in: ctx,
                    throwIfMissing: true
                ) else {
                    return JSValue(undefinedIn: ctx) as Any
                }
                return self.evaluateSandboxedCJSModule(
                    at: reqPath,
                    in: ctx,
                    allowedPolicies: allowedPolicies,
                    state: state
                ) ?? (JSValue(undefinedIn: ctx) as Any)
            }

            if let reqPath = self.resolveModuleFilePath(
                specifier: reqID,
                fromDir: moduleDir,
                allowedPolicies: allowedPolicies,
                in: ctx,
                throwIfMissing: false
            ),
               let loaded = self.evaluateSandboxedCJSModule(
                   at: reqPath,
                   in: ctx,
                   allowedPolicies: allowedPolicies,
                   state: state
               )
            {
                return loaded
            }

            // Match `evaluateTailwindConfig`'s stubRequire for unbundled bare specifiers.
            return [:]
        }

        _ = fn.call(withArguments: [
            exportsObj,
            unsafeBitCast(sandboxedRequire, to: AnyObject.self),
            moduleObj,
            safePath,
            moduleDir,
        ])
        let finalExports = moduleObj.objectForKeyedSubscript("exports") ?? exportsObj
        state.cache[safePath] = finalExports
        return finalExports
    }

    // MARK: - Tailwind v3 Config Loader

    private func loadTailwindConfigSource(
        projectRoot: String,
        entryDir: String,
        allowedPolicies: [SandboxPolicy],
        warnings: inout [String]
    ) -> (path: String, source: String)? {
        let candidateNames = [
            "tailwind.config.ts",
            "tailwind.config.js",
            "tailwind.config.cjs",
            "tailwind.config.mjs",
        ]
        var searchDirs = [projectRoot]
        if entryDir != projectRoot {
            searchDirs.append(entryDir)
        }
        for dir in searchDirs {
            for name in candidateNames {
                let rawPath = (dir as NSString).appendingPathComponent(name)
                guard FileManager.default.fileExists(atPath: rawPath) else { continue }
                guard case let .success(safePath) = Self.resolveAllowedPath(
                    rawPath,
                    relativeTo: dir,
                    allowedPolicies: allowedPolicies
                ) else {
                    warnings.append("Blocked Tailwind config outside sandbox: \(name)")
                    continue
                }
                if let src = try? String(contentsOfFile: safePath, encoding: .utf8) {
                    return (safePath, src)
                }
            }
        }
        return nil
    }

    private func evaluateTailwindConfig(
        source: String,
        filename: String,
        in ctx: JSContext,
        warnings: inout [String]
    ) -> JSValue? {
        let transformed = moduleCompiler.transform(
            source: source,
            filename: filename,
            mode: .workerCJS,
            jsxRuntime: nil,
            defineJSON: nil
        )
        guard transformed.exitCode == 0 else {
            warnings.append("Failed to transpile \(URL(fileURLWithPath: filename).lastPathComponent): \(transformed.error ?? "syntax error")")
            return nil
        }

        var configErr: String?
        let prevHandler = ctx.exceptionHandler
        ctx.exceptionHandler = { _, exc in
            configErr = exc?.toString() ?? "Error evaluating tailwind.config"
        }
        defer { ctx.exceptionHandler = prevHandler }

        let stubRequire: @convention(block) (String) -> Any = { _ in [:] }
        let wrapped = "(function(exports, require, module, __filename, __dirname) {\n\(transformed.code)\n})"
        guard let fn = ctx.evaluateScript(wrapped, withSourceURL: URL(fileURLWithPath: filename)),
              let moduleObj = JSValue(newObjectIn: ctx),
              let exportsObj = JSValue(newObjectIn: ctx)
        else {
            if let configErr {
                warnings.append("Failed to load Tailwind config: \(configErr)")
            }
            return nil
        }

        moduleObj.setObject(exportsObj, forKeyedSubscript: "exports" as NSString)
        let dir = (filename as NSString).deletingLastPathComponent
        _ = fn.call(withArguments: [
            exportsObj,
            unsafeBitCast(stubRequire, to: AnyObject.self),
            moduleObj,
            filename,
            dir,
        ])
        if let configErr {
            warnings.append("Failed to execute Tailwind config: \(configErr)")
            return nil
        }
        let exported = moduleObj.objectForKeyedSubscript("exports") ?? exportsObj
        if let def = exported.objectForKeyedSubscript("default"), !def.isUndefined, !def.isNull {
            return def
        }
        return exported
    }

    // MARK: - Sandbox, Resolution & URL Rewriting Helpers

    static func containsTailwindV3Directives(_ css: String) -> Bool {
        let range = NSRange(css.startIndex..<css.endIndex, in: css)
        return v3DirectiveRegex.firstMatch(in: css, options: [], range: range) != nil
    }

    static func rewriteCSSAssetURLs(
        _ css: String,
        cssFileDirectory: String,
        allowedPolicies: [SandboxPolicy]
    ) -> String {
        let nsCSS = css as NSString
        let fullRange = NSRange(location: 0, length: nsCSS.length)
        let matches = cssURLRegex.matches(in: css, options: [], range: fullRange)
        guard !matches.isEmpty else { return css }

        var rewritten = ""
        var cursor = 0

        for match in matches {
            let matchRange = match.range
            if matchRange.location > cursor {
                rewritten += nsCSS.substring(with: NSRange(location: cursor, length: matchRange.location - cursor))
            }

            let originalToken = nsCSS.substring(with: matchRange)
            let innerRange = match.range(at: 1)
            let rawCaptured = innerRange.location != NSNotFound ? nsCSS.substring(with: innerRange) : ""

            // Preserve `@import url(...)` statements so CSS import resolution handles them via `loadStylesheet`.
            if isImportRuleURL(in: nsCSS, beforeLocation: matchRange.location) {
                rewritten += originalToken
                cursor = matchRange.location + matchRange.length
                continue
            }

            var quote: String? = nil
            var urlText = rawCaptured.trimmingCharacters(in: .whitespacesAndNewlines)
            if urlText.count >= 2,
               (urlText.hasPrefix("'") && urlText.hasSuffix("'"))
               || (urlText.hasPrefix("\"") && urlText.hasSuffix("\""))
            {
                quote = String(urlText.prefix(1))
                urlText = String(urlText.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }

            let lower = urlText.lowercased()
            if urlText.isEmpty
                || urlText.hasPrefix("/")
                || urlText.hasPrefix("#")
                || lower.hasPrefix("data:")
                || lower.hasPrefix("http:")
                || lower.hasPrefix("https:")
                || lower.hasPrefix("blob:")
            {
                rewritten += originalToken
                cursor = matchRange.location + matchRange.length
                continue
            }

            let (pathPart, suffixPart) = splitQueryAndFragment(urlText)
            guard !containsDeniedPathPattern(pathPart) else {
                rewritten += originalToken
                cursor = matchRange.location + matchRange.length
                continue
            }

            if case let .success(safeAbsPath) = resolveAllowedPath(
                pathPart,
                relativeTo: cssFileDirectory,
                allowedPolicies: allowedPolicies
            ) {
                let fsURL = "/@fs" + safeAbsPath + suffixPart
                let resolvedQuote: String
                if let quote {
                    resolvedQuote = quote
                } else if fsURL.rangeOfCharacter(from: .whitespacesAndNewlines) != nil || fsURL.contains(")") {
                    resolvedQuote = "\""
                } else {
                    resolvedQuote = ""
                }
                rewritten += "url(\(resolvedQuote)\(fsURL)\(resolvedQuote))"
            } else {
                rewritten += originalToken
            }

            cursor = matchRange.location + matchRange.length
        }

        if cursor < nsCSS.length {
            rewritten += nsCSS.substring(from: cursor)
        }
        return rewritten
    }

    private static func isImportRuleURL(in nsCSS: NSString, beforeLocation loc: Int) -> Bool {
        let lookbackStart = max(0, loc - 64)
        let prefix = nsCSS.substring(with: NSRange(location: lookbackStart, length: loc - lookbackStart))
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.hasSuffix("@import")
    }

    private static func splitQueryAndFragment(_ rawURL: String) -> (path: String, suffix: String) {
        if let qIdx = rawURL.firstIndex(of: "?") {
            return (String(rawURL[..<qIdx]), String(rawURL[qIdx...]))
        }
        if let hIdx = rawURL.firstIndex(of: "#") {
            return (String(rawURL[..<hIdx]), String(rawURL[hIdx...]))
        }
        return (rawURL, "")
    }

    static func resolveAllowedPath(
        _ rawPath: String,
        relativeTo baseDir: String,
        allowedPolicies: [SandboxPolicy]
    ) -> Result<String, SandboxError> {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else {
            return .failure(.outsideSandbox(rawPath))
        }
        if containsDeniedPathPattern(trimmed) {
            return .failure(.protectedDatabasePath(rawPath))
        }

        for policy in allowedPolicies {
            if case let .success(resolved) = policy.resolvePath(trimmed, relativeTo: baseDir) {
                if containsDeniedPathPattern(resolved) {
                    return .failure(.protectedDatabasePath(rawPath))
                }
                return .success(resolved)
            }
        }
        return .failure(.outsideSandbox(rawPath))
    }

    public static func containsDeniedPathPattern(_ path: String) -> Bool {
        let normalized = path.replacingOccurrences(of: "\\", with: "/").lowercased()
        if normalized.contains("/vibearborinternal.noindex/db/")
            || normalized.hasSuffix("/vibearborinternal.noindex/db")
            || normalized == "vibearborinternal.noindex/db"
            || normalized.hasPrefix("vibearborinternal.noindex/db/")
        {
            return true
        }
        let segments = normalized.split(separator: "/", omittingEmptySubsequences: true)
        for segment in segments {
            if segment == ".git" || segment == ".env" || segment.hasPrefix(".env.") {
                return true
            }
        }
        return false
    }

    private static func resolveRelativeStylesheet(
        _ id: String,
        baseDir: String,
        allowedPolicies: [SandboxPolicy]
    ) -> Result<String, SandboxError> {
        let candidates: [String]
        if id.lowercased().hasSuffix(".css") {
            candidates = [id]
        } else {
            candidates = [id, id + ".css", (id as NSString).appendingPathComponent("index.css")]
        }

        var lastSandboxErr: SandboxError?
        for candidate in candidates {
            switch resolveAllowedPath(candidate, relativeTo: baseDir, allowedPolicies: allowedPolicies) {
            case let .success(path):
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
                    return .success(path)
                }
            case let .failure(err):
                lastSandboxErr = err
            }
        }
        return .failure(lastSandboxErr ?? .outsideSandbox(id))
    }

    private static func resolveNodeModulesCSS(
        specifier: String,
        fromDir: String,
        allowedPolicies: [SandboxPolicy]
    ) -> String? {
        let (pkgName, subpath) = splitPackageSpecifier(specifier)
        guard !pkgName.isEmpty,
              !pkgName.contains(".."),
              !pkgName.contains("\0"),
              !containsDeniedPathPattern(specifier)
        else {
            return nil
        }

        var searchDir = (try? SandboxPolicy.normalize(fromDir)) ?? fromDir
        while true {
            let nmDir = (searchDir as NSString).appendingPathComponent("node_modules")
            let pkgDir = (nmDir as NSString).appendingPathComponent(pkgName)
            if FileManager.default.fileExists(atPath: pkgDir) {
                if let resolved = resolvePackageCSSDirectory(pkgDir: pkgDir, subpath: subpath) {
                    if case let .success(safe) = resolveAllowedPath(
                        resolved,
                        relativeTo: searchDir,
                        allowedPolicies: allowedPolicies
                    ) {
                        return safe
                    }
                }
            }

            let isAtRoot = allowedPolicies.contains(where: { $0.resolvedRoot == searchDir })
            if isAtRoot || searchDir == "/" || searchDir.isEmpty {
                break
            }
            let parent = (searchDir as NSString).deletingLastPathComponent
            if parent == searchDir { break }
            searchDir = parent
        }
        return nil
    }

    private static func resolvePackageCSSDirectory(pkgDir: String, subpath: String?) -> String? {
        let pkgJSONPath = (pkgDir as NSString).appendingPathComponent("package.json")
        if let data = FileManager.default.contents(atPath: pkgJSONPath),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            if let exports = json["exports"] {
                let key = subpath.map { "./\($0)" } ?? "."
                if let target = resolveExportsCSS(exports: exports, key: key) {
                    let full = (pkgDir as NSString).appendingPathComponent(target)
                    if let probed = probeCSSFile(at: full) {
                        return probed
                    }
                }
            }
            if subpath == nil {
                for field in ["style", "sass", "main"] {
                    if let entry = json[field] as? String, !entry.isEmpty {
                        let full = (pkgDir as NSString).appendingPathComponent(entry)
                        if let probed = probeCSSFile(at: full) {
                            return probed
                        }
                    }
                }
            }
        }

        if let subpath {
            let full = (pkgDir as NSString).appendingPathComponent(subpath)
            return probeCSSFile(at: full)
        }
        return probeCSSFile(at: (pkgDir as NSString).appendingPathComponent("index.css"))
    }

    private static func resolveExportsCSS(exports: Any, key: String) -> String? {
        if let str = exports as? String {
            return key == "." ? str : nil
        }
        guard let dict = exports as? [String: Any] else { return nil }
        let isSubpathMap = dict.keys.contains { $0.hasPrefix(".") }
        if isSubpathMap {
            if let direct = dict[key] {
                return resolveExportsCSSCondition(direct)
            }
            for (pattern, val) in dict where pattern.contains("*") {
                if let starIdx = pattern.firstIndex(of: "*") {
                    let prefix = String(pattern[..<starIdx])
                    let suffix = String(pattern[pattern.index(after: starIdx)...])
                    if key.hasPrefix(prefix), key.hasSuffix(suffix), key.count >= prefix.count + suffix.count {
                        let start = key.index(key.startIndex, offsetBy: prefix.count)
                        let end = key.index(key.endIndex, offsetBy: -suffix.count)
                        let wildcard = String(key[start..<end])
                        if let resolved = resolveExportsCSSCondition(val) {
                            return resolved.replacingOccurrences(of: "*", with: wildcard)
                        }
                    }
                }
            }
            return nil
        } else if key == "." {
            return resolveExportsCSSCondition(dict)
        }
        return nil
    }

    private static func resolveExportsCSSCondition(_ value: Any) -> String? {
        if let str = value as? String {
            return str
        }
        if let arr = value as? [Any] {
            for item in arr {
                if let hit = resolveExportsCSSCondition(item) { return hit }
            }
            return nil
        }
        guard let dict = value as? [String: Any] else { return nil }
        for cond in ["style", "import", "default"] {
            if let entry = dict[cond], let resolved = resolveExportsCSSCondition(entry) {
                return resolved
            }
        }
        return nil
    }

    private static func probeCSSFile(at rawPath: String) -> String? {
        let fm = FileManager.default
        let normalized = (try? SandboxPolicy.normalize(rawPath)) ?? rawPath
        let candidates = normalized.lowercased().hasSuffix(".css")
            ? [normalized]
            : [normalized, normalized + ".css", (normalized as NSString).appendingPathComponent("index.css")]
        for cand in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: cand, isDirectory: &isDir), !isDir.boolValue {
                return cand
            }
        }
        return nil
    }

    private static func probeScriptFile(at rawPath: String) -> String? {
        let fm = FileManager.default
        let normalized = (try? SandboxPolicy.normalize(rawPath)) ?? rawPath
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: normalized, isDirectory: &isDir), !isDir.boolValue {
            return normalized
        }
        for ext in [".ts", ".js", ".mjs", ".cjs"] {
            let cand = normalized + ext
            if fm.fileExists(atPath: cand, isDirectory: &isDir), !isDir.boolValue {
                return cand
            }
        }
        return nil
    }

    private static func splitPackageSpecifier(_ specifier: String) -> (pkgName: String, subpath: String?) {
        let parts = specifier.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty else { return ("", nil) }
        if parts[0].hasPrefix("@"), parts.count >= 2 {
            let pkg = "\(parts[0])/\(parts[1])"
            let sub = parts.count > 2 ? parts.dropFirst(2).joined(separator: "/") : nil
            return (pkg, sub?.isEmpty == true ? nil : sub)
        }
        let pkg = parts[0]
        let sub = parts.count > 1 ? parts.dropFirst(1).joined(separator: "/") : nil
        return (pkg, sub?.isEmpty == true ? nil : sub)
    }

    private static func fileStatSignature(atPath path: String) -> FileStatSignature? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        let mtimeNs = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        return FileStatSignature(mtimeNs: mtimeNs, size: Int64(st.st_size))
    }

    private static func elapsedMs(since startNs: UInt64) -> Double {
        Double(JSEventLoop.monotonicNowNs() &- startNs) / 1_000_000.0
    }

    private static func jsonStringLiteral(_ value: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes]),
              let arrStr = String(data: data, encoding: .utf8),
              arrStr.count >= 2
        else {
            return nil
        }
        return String(arrStr.dropFirst().dropLast())
    }

    private static let v3DirectiveRegex = try! NSRegularExpression(
        pattern: #"@tailwind\s+(?:base|components|utilities)\b"#,
        options: [.caseInsensitive]
    )

    private static let cssURLRegex = try! NSRegularExpression(
        pattern: #"url\(\s*('[^']*'|"[^"]*"|[^)'"\s]+)\s*\)"#,
        options: [.caseInsensitive]
    )

    private final class ImportedStylesheetTracker {
        private let lock = NSLock()
        private var files: [String: FileStatSignature] = [:]
        private var warnings: [String] = []

        func recordImportedFile(path: String, stat: FileStatSignature) {
            lock.withLock {
                files[path] = stat
            }
        }

        func addWarning(_ warning: String) {
            lock.withLock {
                warnings.append(warning)
            }
        }

        func snapshot() -> [String: FileStatSignature] {
            lock.withLock { files }
        }

        func warningsSnapshot() -> [String] {
            lock.withLock { warnings }
        }
    }

    private enum CompilerHostError: Error, LocalizedError {
        case missingAsset(String)
        case contextCreationFailed(String)
        case evaluationFailed(String)
        case eventLoopStopped

        var errorDescription: String? {
            switch self {
            case let .missingAsset(name):
                return "Missing compiler asset '\(name)' in BunRuntime assets directory."
            case let .contextCreationFailed(kind):
                return "Failed to allocate JavaScriptCore context for \(kind)."
            case let .evaluationFailed(detail):
                return "Failed to initialize Tailwind compiler: \(detail)"
            case .eventLoopStopped:
                return "TailwindCompilerHost event loop stopped."
            }
        }
    }
}
