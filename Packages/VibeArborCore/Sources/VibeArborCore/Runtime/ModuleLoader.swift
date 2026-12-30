import Foundation
import JavaScriptCore
import VibeArborContracts

/// Multi-file ESM/CJS module loader and resolver backed by `any JSModuleCompiling` and `SandboxPolicy`.
final class ModuleLoader {
    private final class LoadFrame {
        let moduleObj: JSValue
        var hasTLA: Bool = false
        var childTLAPromises: [JSValue] = []

        init(moduleObj: JSValue) {
            self.moduleObj = moduleObj
        }
    }

    private enum MockEntry {
        case factory(JSValue)
        case resolved(JSValue)
    }

    private unowned let session: JSSession
    private let compiler: any JSModuleCompiling
    private var moduleCache: [String: JSValue] = [:]
    private var moduleMocks: [String: MockEntry] = [:]
    private var fallbackModules: [String: JSValue] = [:]
    private var resolutionCache: [String: String] = [:]
    private var loadStack: [LoadFrame] = []
    private var entrypointPath: String?

    private static let probeExtensions = [".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs", ".json"]

    init(session: JSSession, compiler: any JSModuleCompiling) {
        self.session = session
        self.compiler = compiler
    }

    var currentEntrypointPath: String? {
        entrypointPath
    }

    func clearCache() {
        moduleCache.removeAll()
        moduleMocks.removeAll()
        fallbackModules.removeAll()
        resolutionCache.removeAll()
        loadStack.removeAll()
    }

    func registerFallbackModule(specifier: String, exports: JSValue) {
        fallbackModules[specifier] = exports
    }

    func registerModuleMock(specifier: String, fromFile: String, factory: JSValue?) {
        let keys = mockKeys(for: specifier, fromFile: fromFile)
        let mockValue: JSValue?
        if let factory, !factory.isUndefined {
            mockValue = factory
        } else if let ctx = session.context, let nullVal = JSValue(nullIn: ctx) {
            // `vi.mock("./mod")` without factory -> auto-mock sentinel
            mockValue = nullVal
        } else {
            mockValue = nil
        }
        if let mockValue {
            for key in keys {
                moduleMocks[key] = .factory(mockValue)
            }
        }
        for key in keys {
            moduleCache.removeValue(forKey: key)
        }
        moduleCache.removeValue(forKey: specifier)
    }

    func registerResolvedModuleMock(specifier: String, fromFile: String, exports: JSValue) {
        let keys = mockKeys(for: specifier, fromFile: fromFile)
        for key in keys {
            moduleMocks[key] = .resolved(exports)
            moduleCache.removeValue(forKey: key)
        }
        moduleCache.removeValue(forKey: specifier)
    }

    func unregisterModuleMock(specifier: String, fromFile: String) {
        let keys = mockKeys(for: specifier, fromFile: fromFile)
        for key in keys {
            moduleMocks.removeValue(forKey: key)
            moduleCache.removeValue(forKey: key)
        }
        moduleMocks.removeValue(forKey: specifier)
        moduleCache.removeValue(forKey: specifier)
    }

    func resetModules() {
        moduleCache.removeAll()
    }

    func clearModuleMocks() {
        moduleMocks.removeAll()
    }

    func installRequireGlobal(on context: JSContext) {
        _ = context.evaluateScript(Self.moduleHelperJS)

        let resolveHook: @convention(block) (String, String) -> String = { [weak self] specifier, fromFile in
            guard let self else { return specifier }
            do {
                return try self.resolveSpecifier(specifier, fromFile: fromFile, isRequireContext: true)
            } catch {
                self.session.throwJS(error.localizedDescription)
                return ""
            }
        }
        context.setObject(resolveHook, forKeyedSubscript: "__vaResolveModule" as NSString)

        let globalRequire = makeRequireFunction(
            fromFile: (session.cwd as NSString).appendingPathComponent("index.js"),
            isRequireContext: true
        )
        context.setObject(globalRequire, forKeyedSubscript: "require" as NSString)
    }

    @discardableResult
    func loadEntry(filePath: String) -> JSValue? {
        let resolved: String
        switch session.sandbox.resolvePath(filePath, relativeTo: session.cwd) {
        case let .success(safe):
            resolved = safe
        case let .failure(err):
            session.lastError = err.localizedDescription
            session.throwJS(err.localizedDescription)
            return nil
        }
        self.entrypointPath = resolved
        let result = loadModule(atCanonicalPath: resolved, isRequireContext: false, isEntry: true)
        if let ctx = session.context, let exc = ctx.exception, session.lastError == nil, session.exitCode == nil {
            let msg = exc.toString() ?? "Unknown JavaScript exception"
            if !msg.contains(JSSession.processExitSentinelPrefix) {
                session.lastError = msg
            }
            ctx.exception = nil
        }
        return result
    }

    @discardableResult
    func evalInlineScript(
        source: String,
        filename: String,
        isESMInput: Bool = false,
        printResult: Bool = false
    ) -> JSValue? {
        guard let ctx = session.context else { return nil }
        if !session.stripTypesEnabled && Self.isTypeScriptFilename(filename) {
            session.throwJSError(
                "TypeScript type stripping is disabled (--no-strip-types): cannot evaluate '\(filename)'",
                code: "ERR_UNSUPPORTED_NODE_MODULES_TYPE_STRIPPING"
            )
            return nil
        }

        if printResult {
            let stripped = Self.isTypeScriptFilename(filename)
                ? (compileToWorkerCJS(source: source, filename: filename)?.code ?? source)
                : FallbackScriptTransformer.rewriteDynamicImportsAndMeta(source)
            let dir = (filename as NSString).deletingLastPathComponent
            let req = makeRequireFunction(fromFile: filename, isRequireContext: !isESMInput)
            guard let moduleObj = JSValue(newObjectIn: ctx),
                  let exportsObj = JSValue(newObjectIn: ctx)
            else {
                return nil
            }
            moduleObj.setObject(exportsObj, forKeyedSubscript: "exports" as NSString)
            moduleObj.setObject(filename, forKeyedSubscript: "id" as NSString)
            moduleObj.setObject(filename, forKeyedSubscript: "filename" as NSString)
            moduleObj.setObject(true, forKeyedSubscript: "loaded" as NSString)
            let importMeta = makeImportMeta(filename: filename, dirname: dir, isMain: true)
            let dynamicImport = makeDynamicImport(fromFile: filename)

            ctx.setObject(stripped, forKeyedSubscript: "__vaEvalPrintSrc" as NSString)
            let wrappedPrint = """
            (function(exports, require, module, __filename, __dirname, __vaImportMeta, __vaDynamicImport) {
                var __vaPrintVal = eval(__vaEvalPrintSrc);
                __vaStdout(__vaUtilModule.inspect(__vaPrintVal));
                return __vaPrintVal;
            })
            """
            let fn = ctx.evaluateScript(wrappedPrint, withSourceURL: URL(fileURLWithPath: filename))
            let res = fn?.call(withArguments: [
                exportsObj,
                req,
                moduleObj,
                filename,
                dir,
                importMeta,
                dynamicImport,
            ])
            ctx.setObject(JSValue(undefinedIn: ctx), forKeyedSubscript: "__vaEvalPrintSrc" as NSString)
            return res
        }

        guard let compiled = compileToWorkerCJS(source: source, filename: filename) else { return nil }
        let code = compiled.code

        let dir = (filename as NSString).deletingLastPathComponent
        let req = makeRequireFunction(fromFile: filename, isRequireContext: !isESMInput)
        guard let moduleObj = JSValue(newObjectIn: ctx),
              let exportsObj = JSValue(newObjectIn: ctx)
        else {
            return nil
        }
        moduleObj.setObject(exportsObj, forKeyedSubscript: "exports" as NSString)
        moduleObj.setObject(filename, forKeyedSubscript: "id" as NSString)
        moduleObj.setObject(filename, forKeyedSubscript: "filename" as NSString)
        moduleObj.setObject(false, forKeyedSubscript: "loaded" as NSString)

        let importMeta = makeImportMeta(filename: filename, dirname: dir, isMain: true)
        let dynamicImport = makeDynamicImport(fromFile: filename)

        let fnHeader = compiled.hasTopLevelAwait
            ? "(async function(exports, require, module, __filename, __dirname, __vaImportMeta, __vaDynamicImport) {\n\(code)\n})"
            : "(function(exports, require, module, __filename, __dirname, __vaImportMeta, __vaDynamicImport) {\n\(code)\n})"
        guard let fn = ctx.evaluateScript(fnHeader, withSourceURL: URL(fileURLWithPath: filename)),
              !fn.isUndefined
        else {
            return nil
        }

        let result = fn.call(withArguments: [
            exportsObj,
            req,
            moduleObj,
            filename,
            dir,
            importMeta,
            dynamicImport,
        ])
        if compiled.hasTopLevelAwait, let result, !result.isUndefined {
            ctx.setObject(result, forKeyedSubscript: "__vaLastTLAPromise" as NSString)
            _ = ctx.evaluateScript("""
            if (__vaLastTLAPromise && typeof __vaLastTLAPromise.then === "function") {
                __vaLastTLAPromise.then(undefined, function(err) {
                    __vaStderr(err && err.stack ? err.stack : String(err));
                    __vaProcessExit(1);
                });
            }
            """)
            ctx.setObject(JSValue(undefinedIn: ctx), forKeyedSubscript: "__vaLastTLAPromise" as NSString)
        }
        moduleObj.setObject(true, forKeyedSubscript: "loaded" as NSString)
        return result
    }

    func require(specifier: String, fromFile: String, isRequireContext: Bool = true) -> JSValue? {
        guard let ctx = session.context else { return nil }

        // Check DOM/Snapshot test warnings (only when no DOM environment is active)
        if specifier == "@testing-library/react" || specifier == "jsdom" || specifier == "happy-dom" {
            if !session.isDOMEnvironmentActive {
                session.appendStderr("Warning: '\(specifier)' requires a browser DOM environment (DOM/snapshot tests are scheduled post-M8).\n")
            }
        }

        // Check mock overrides first (exact specifier or resolved path)
        if let mockFactory = moduleMocks[specifier] {
            return evaluateMockFactory(mockFactory, specifier: specifier, fromFile: fromFile, cacheKey: specifier, in: ctx)
        }

        if let testRunner = session.testRunnerBridge,
           specifier == "bun:test" || specifier == "vitest" || specifier == "node:test" || specifier == "@jest/globals"
        {
            return testRunner.testModuleExports(specifier: specifier, in: ctx)
        }

        if NodeBuiltins.builtinSpecifiers.contains(specifier) {
            if specifier == "node:test" {
                let runner = TestRunner.installStub(on: ctx, session: session)
                return runner.testModuleExports(specifier: specifier, in: ctx)
            }
            let createReq: @convention(block) (String) -> JSValue = { [weak self] targetFile in
                guard let self else { return JSValue() }
                return self.makeRequireFunction(fromFile: targetFile, isRequireContext: true)
            }
            if let builtin = NodeBuiltins.resolveBuiltinModule(specifier: specifier, session: session, createRequireFn: createReq) {
                return builtin
            }
        }

        if specifier == "bun:test" || specifier == "vitest" || specifier == "@jest/globals" {
            let runner = TestRunner.installStub(on: ctx, session: session)
            return runner.testModuleExports(specifier: specifier, in: ctx)
        }

        let canonicalPath: String
        do {
            canonicalPath = try resolveSpecifier(specifier, fromFile: fromFile, isRequireContext: isRequireContext)
        } catch {
            if let fallback = fallbackModules[specifier] {
                return fallback
            }
            if let scopeMessage = Self.unsupportedDesktopPackageMessage(for: specifier) {
                session.throwJS(scopeMessage)
            } else {
                session.throwJSError(error.localizedDescription, code: "MODULE_NOT_FOUND")
            }
            return JSValue(undefinedIn: ctx)
        }

        if let mockFactory = moduleMocks[canonicalPath] {
            return evaluateMockFactory(mockFactory, specifier: specifier, fromFile: fromFile, cacheKey: canonicalPath, in: ctx)
        }

        return loadModule(atCanonicalPath: canonicalPath, isRequireContext: isRequireContext)
    }

    func importActual(specifier: String, fromFile: String) -> JSValue? {
        guard let ctx = session.context else { return nil }
        if let testRunner = session.testRunnerBridge,
           specifier == "bun:test" || specifier == "vitest" || specifier == "node:test" || specifier == "@jest/globals"
        {
            return testRunner.testModuleExports(specifier: specifier, in: ctx)
        }
        if NodeBuiltins.builtinSpecifiers.contains(specifier) {
            let createReq: @convention(block) (String) -> JSValue = { [weak self] targetFile in
                guard let self else { return JSValue() }
                return self.makeRequireFunction(fromFile: targetFile, isRequireContext: true)
            }
            if let builtin = NodeBuiltins.resolveBuiltinModule(specifier: specifier, session: session, createRequireFn: createReq) {
                return builtin
            }
        }

        let canonicalPath: String
        do {
            canonicalPath = try resolveSpecifier(specifier, fromFile: fromFile, isRequireContext: false)
        } catch {
            session.throwJSError(error.localizedDescription, code: "MODULE_NOT_FOUND")
            return JSValue(undefinedIn: ctx)
        }

        let savedCached = moduleCache.removeValue(forKey: canonicalPath)
        let savedMock = moduleMocks.removeValue(forKey: canonicalPath)
        let savedBareMock = (canonicalPath != specifier) ? moduleMocks.removeValue(forKey: specifier) : nil
        let actual = loadModule(atCanonicalPath: canonicalPath, isRequireContext: false)
        if let savedMock {
            moduleMocks[canonicalPath] = savedMock
        }
        if let savedBareMock {
            moduleMocks[specifier] = savedBareMock
        }
        if let savedCached {
            moduleCache[canonicalPath] = savedCached
        } else {
            moduleCache.removeValue(forKey: canonicalPath)
        }
        return actual
    }

    func importMock(specifier: String, fromFile: String) -> JSValue? {
        guard let ctx = session.context else { return nil }
        if let mockFactory = moduleMocks[specifier] {
            return evaluateMockFactory(mockFactory, specifier: specifier, fromFile: fromFile, cacheKey: specifier, in: ctx)
        }
        if let canonical = try? resolveSpecifier(specifier, fromFile: fromFile, isRequireContext: false),
           let mockFactory = moduleMocks[canonical]
        {
            return evaluateMockFactory(mockFactory, specifier: specifier, fromFile: fromFile, cacheKey: canonical, in: ctx)
        }
        guard let actual = importActual(specifier: specifier, fromFile: fromFile) else {
            return JSValue(undefinedIn: ctx)
        }
        return ctx.objectForKeyedSubscript("__vaAutoMockObject")?.call(withArguments: [actual]) ?? actual
    }

    private func dynamicImportEntry(specifier: String, fromFile: String) -> JSValue? {
        guard let ctx = session.context else { return nil }
        guard let exportsVal = require(specifier: specifier, fromFile: fromFile, isRequireContext: false) else {
            return nil
        }
        if ctx.exception != nil || session.lastError != nil {
            return nil
        }
        var tlaPromise: JSValue?
        if let canonical = try? resolveSpecifier(specifier, fromFile: fromFile, isRequireContext: false),
           let modObj = moduleCache[canonical]
        {
            let p = modObj.objectForKeyedSubscript("_tlaPromise")
            if let p, !p.isUndefined, !p.isNull {
                tlaPromise = p
            }
        }
        guard let entry = JSValue(newObjectIn: ctx) else { return exportsVal }
        entry.setObject(exportsVal, forKeyedSubscript: "exports" as NSString)
        if let tlaPromise {
            entry.setObject(tlaPromise, forKeyedSubscript: "promise" as NSString)
        }
        return entry
    }

    // MARK: - Module Execution & Caching

    private func loadModule(atCanonicalPath canonicalPath: String, isRequireContext: Bool, isEntry: Bool = false) -> JSValue? {
        guard let ctx = session.context else { return nil }

        if let cached = moduleCache[canonicalPath] {
            let cachedHasTLA = cached.objectForKeyedSubscript("_hasTLA")?.toBool() == true
            if cachedHasTLA {
                if isRequireContext {
                    session.throwJSError(
                        "ERR_REQUIRE_ASYNC_MODULE: require() cannot be used on an ESM graph with top-level await ('\(canonicalPath)')",
                        code: "ERR_REQUIRE_ASYNC_MODULE"
                    )
                    return JSValue(undefinedIn: ctx)
                }
                if let parentFrame = loadStack.last {
                    parentFrame.hasTLA = true
                    if let cachedPromise = cached.objectForKeyedSubscript("_tlaPromise"),
                       !cachedPromise.isUndefined, !cachedPromise.isNull
                    {
                        parentFrame.childTLAPromises.append(cachedPromise)
                    }
                }
            }
            let cachedExports = cached.objectForKeyedSubscript("exports")
            return Self.unwrapModuleExportsIfPresent(cachedExports, isRequireContext: isRequireContext)
        }

        if !session.stripTypesEnabled && Self.isTypeScriptFilename(canonicalPath) {
            session.throwJSError(
                "TypeScript type stripping is disabled (--no-strip-types): cannot load '\(canonicalPath)'",
                code: "ERR_UNSUPPORTED_NODE_MODULES_TYPE_STRIPPING"
            )
            return JSValue(undefinedIn: ctx)
        }

        guard let moduleObj = JSValue(newObjectIn: ctx),
              let exportsObj = JSValue(newObjectIn: ctx)
        else {
            return nil
        }
        moduleObj.setObject(exportsObj, forKeyedSubscript: "exports" as NSString)
        moduleObj.setObject(canonicalPath, forKeyedSubscript: "id" as NSString)
        moduleObj.setObject(canonicalPath, forKeyedSubscript: "filename" as NSString)
        moduleObj.setObject(false, forKeyedSubscript: "loaded" as NSString)

        // Register BEFORE executing body so circular dependencies observe `module.exports` and live getters.
        moduleCache[canonicalPath] = moduleObj

        let assetSuffix: String?
        let rawPathWithoutSuffix: String
        if canonicalPath.hasSuffix("?url") {
            assetSuffix = "?url"
            rawPathWithoutSuffix = String(canonicalPath.dropLast(4))
        } else if canonicalPath.hasSuffix("?raw") {
            assetSuffix = "?raw"
            rawPathWithoutSuffix = String(canonicalPath.dropLast(4))
        } else if canonicalPath.hasSuffix("?inline") {
            assetSuffix = "?inline"
            rawPathWithoutSuffix = String(canonicalPath.dropLast(7))
        } else {
            assetSuffix = nil
            rawPathWithoutSuffix = canonicalPath
        }

        if let assetSuffix {
            guard case let .success(safeAssetPath) = session.sandbox.resolvePath(rawPathWithoutSuffix, relativeTo: session.cwd) else {
                moduleCache.removeValue(forKey: canonicalPath)
                session.throwJSError("EACCES: asset path escapes sandbox '\(rawPathWithoutSuffix)'", code: "EACCES")
                return JSValue(undefinedIn: ctx)
            }
            exportsObj.setObject(true, forKeyedSubscript: "__esModule" as NSString)
            switch assetSuffix {
            case "?url":
                let normCwd = (try? SandboxPolicy.normalize(session.cwd)) ?? session.cwd
                let cwdPrefix = normCwd.hasSuffix("/") ? normCwd : normCwd + "/"
                let urlStr = safeAssetPath.hasPrefix(cwdPrefix)
                    ? "/" + String(safeAssetPath.dropFirst(cwdPrefix.count))
                    : safeAssetPath
                exportsObj.setObject(urlStr, forKeyedSubscript: "default" as NSString)
            case "?raw":
                guard let rawText = try? String(contentsOfFile: safeAssetPath, encoding: .utf8) else {
                    moduleCache.removeValue(forKey: canonicalPath)
                    session.throwJSError("Error: Cannot read asset '\(safeAssetPath)'", code: "ENOENT")
                    return JSValue(undefinedIn: ctx)
                }
                exportsObj.setObject(rawText, forKeyedSubscript: "default" as NSString)
            case "?inline":
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: safeAssetPath)) else {
                    moduleCache.removeValue(forKey: canonicalPath)
                    session.throwJSError("Error: Cannot read asset '\(safeAssetPath)'", code: "ENOENT")
                    return JSValue(undefinedIn: ctx)
                }
                let mime = Self.inferAssetMimeType(forPath: safeAssetPath)
                let dataURI = "data:\(mime);base64,\(data.base64EncodedString())"
                exportsObj.setObject(dataURI, forKeyedSubscript: "default" as NSString)
            default:
                break
            }
            moduleObj.setObject(true, forKeyedSubscript: "loaded" as NSString)
            return Self.unwrapModuleExportsIfPresent(exportsObj, isRequireContext: isRequireContext)
        }

        guard let source = try? String(contentsOfFile: canonicalPath, encoding: .utf8) else {
            moduleCache.removeValue(forKey: canonicalPath)
            session.throwJSError("Error: Cannot read module '\(canonicalPath)'", code: "ENOENT")
            return JSValue(undefinedIn: ctx)
        }

        if canonicalPath.lowercased().hasSuffix(".json") {
            let prevError = session.lastError
            session.lastError = nil
            let jsonParse = ctx.objectForKeyedSubscript("JSON")?.objectForKeyedSubscript("parse")
            guard let parsed = jsonParse?.call(withArguments: [source]),
                  session.lastError == nil,
                  ctx.exception == nil
            else {
                let errMsg = session.lastError ?? ctx.exception?.toString() ?? "SyntaxError: Invalid JSON in '\(canonicalPath)'"
                moduleCache.removeValue(forKey: canonicalPath)
                session.lastError = prevError
                session.throwJS(errMsg)
                return JSValue(undefinedIn: ctx)
            }
            session.lastError = prevError
            moduleObj.setObject(parsed, forKeyedSubscript: "exports" as NSString)
            moduleObj.setObject(true, forKeyedSubscript: "loaded" as NSString)
            return parsed
        }

        guard let compiled = compileToWorkerCJS(source: source, filename: canonicalPath) else {
            moduleCache.removeValue(forKey: canonicalPath)
            return JSValue(undefinedIn: ctx)
        }

        let isESMFile = Self.isESMModule(
            atPath: canonicalPath,
            source: source,
            sandboxRoot: session.sandbox.resolvedRoot
        )
        let effectiveHasTLA = (isESMFile || (session.testRunnerBridge != nil && !isRequireContext)) && compiled.hasTopLevelAwait

        if effectiveHasTLA {
            moduleObj.setObject(true, forKeyedSubscript: "_hasTLA" as NSString)
            if isRequireContext {
                moduleCache.removeValue(forKey: canonicalPath)
                session.throwJSError(
                    "ERR_REQUIRE_ASYNC_MODULE: require() cannot be used on an ESM graph with top-level await ('\(canonicalPath)')",
                    code: "ERR_REQUIRE_ASYNC_MODULE"
                )
                return JSValue(undefinedIn: ctx)
            }
        }

        let compiledCode = compiled.code
        let dirname = (canonicalPath as NSString).deletingLastPathComponent
        let scopedRequire = makeRequireFunction(fromFile: canonicalPath, isRequireContext: !isESMFile)
        let importMeta = makeImportMeta(
            filename: canonicalPath,
            dirname: dirname,
            isMain: canonicalPath == entrypointPath
        )
        let dynamicImport = makeDynamicImport(fromFile: canonicalPath)

        let wrapped = effectiveHasTLA
            ? "(async function(exports, require, module, __filename, __dirname, __vaImportMeta, __vaDynamicImport) {\n\(compiledCode)\n})"
            : "(function(exports, require, module, __filename, __dirname, __vaImportMeta, __vaDynamicImport) {\n\(compiledCode)\n})"
        let prevError = session.lastError
        session.lastError = nil

        guard let fn = ctx.evaluateScript(wrapped, withSourceURL: URL(fileURLWithPath: canonicalPath)),
              session.lastError == nil,
              ctx.exception == nil,
              !fn.isUndefined
        else {
            let errMsg = session.lastError ?? ctx.exception?.toString() ?? "SyntaxError: Failed to compile module '\(canonicalPath)'"
            moduleCache.removeValue(forKey: canonicalPath)
            session.lastError = prevError
            session.throwJS(errMsg)
            return JSValue(undefinedIn: ctx)
        }

        let frame = LoadFrame(moduleObj: moduleObj)
        frame.hasTLA = effectiveHasTLA
        loadStack.append(frame)

        let callResult = fn.call(withArguments: [
            exportsObj,
            scopedRequire,
            moduleObj,
            canonicalPath,
            dirname,
            importMeta,
            dynamicImport,
        ])

        _ = loadStack.popLast()

        if let code = session.exitCode {
            moduleCache.removeValue(forKey: canonicalPath)
            session.lastError = prevError
            session.throwJS("\(JSSession.processExitSentinelPrefix)\(code)")
            return JSValue(undefinedIn: ctx)
        }

        if session.lastError != nil || ctx.exception != nil {
            let errMsg = session.lastError ?? ctx.exception?.toString() ?? "Error executing module '\(canonicalPath)'"
            moduleCache.removeValue(forKey: canonicalPath)
            session.lastError = prevError
            session.throwJS(errMsg)
            return JSValue(undefinedIn: ctx)
        }

        var combinedPromises: [JSValue] = frame.childTLAPromises
        if compiled.hasTopLevelAwait, let callResult, !callResult.isUndefined, !callResult.isNull {
            combinedPromises.insert(callResult, at: 0)
        }

        var combinedTLAPromise: JSValue?
        if !combinedPromises.isEmpty {
            if combinedPromises.count == 1 {
                combinedTLAPromise = combinedPromises[0]
            } else if let promiseCtor = ctx.objectForKeyedSubscript("Promise"),
                      let allFn = promiseCtor.objectForKeyedSubscript("all"),
                      let jsArr = JSValue(newArrayIn: ctx)
            {
                for (idx, p) in combinedPromises.enumerated() {
                    jsArr.setObject(p, atIndexedSubscript: idx)
                }
                combinedTLAPromise = allFn.call(withArguments: [jsArr])
            }
        }

        if frame.hasTLA {
            moduleObj.setObject(true, forKeyedSubscript: "_hasTLA" as NSString)
            if let combinedTLAPromise {
                moduleObj.setObject(combinedTLAPromise, forKeyedSubscript: "_tlaPromise" as NSString)
            }
            if isRequireContext {
                moduleCache.removeValue(forKey: canonicalPath)
                session.lastError = prevError
                session.throwJSError(
                    "ERR_REQUIRE_ASYNC_MODULE: require() cannot be used on an ESM graph with top-level await ('\(canonicalPath)')",
                    code: "ERR_REQUIRE_ASYNC_MODULE"
                )
                return JSValue(undefinedIn: ctx)
            }
            if let parentFrame = loadStack.last {
                parentFrame.hasTLA = true
                if let combinedTLAPromise {
                    parentFrame.childTLAPromises.append(combinedTLAPromise)
                }
            }
            if isEntry, let combinedTLAPromise {
                ctx.setObject(combinedTLAPromise, forKeyedSubscript: "__vaLastTLAPromise" as NSString)
                _ = ctx.evaluateScript("""
                if (__vaLastTLAPromise && typeof __vaLastTLAPromise.then === "function") {
                    __vaLastTLAPromise.then(undefined, function(err) {
                        __vaStderr(err && err.stack ? err.stack : String(err));
                        __vaProcessExit(1);
                    });
                }
                """)
                ctx.setObject(JSValue(undefinedIn: ctx), forKeyedSubscript: "__vaLastTLAPromise" as NSString)
            }
        }

        session.lastError = prevError
        moduleObj.setObject(true, forKeyedSubscript: "loaded" as NSString)
        let finalExports = moduleObj.objectForKeyedSubscript("exports")
        return Self.unwrapModuleExportsIfPresent(finalExports, isRequireContext: isRequireContext)
    }

    private static func unwrapModuleExportsIfPresent(_ exports: JSValue?, isRequireContext: Bool) -> JSValue? {
        guard isRequireContext, let exports, exports.isObject, !exports.isNull, !exports.isUndefined else {
            return exports
        }
        if exports.hasProperty("module.exports"),
           let customExports = exports.objectForKeyedSubscript("module.exports"),
           !customExports.isUndefined
        {
            return customExports
        }
        return exports
    }

    static func inferAssetMimeType(forPath path: String) -> String {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "json": return "application/json"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "css": return "text/css"
        case "txt": return "text/plain"
        case "wasm": return "application/wasm"
        default: return "application/octet-stream"
        }
    }

    static func isTypeScriptFilename(_ filename: String) -> Bool {
        let lower = filename.lowercased()
        return lower.hasSuffix(".ts") || lower.hasSuffix(".tsx") || lower.hasSuffix(".mts") || lower.hasSuffix(".cts")
    }

    private static func isESMModule(atPath path: String, source: String, sandboxRoot: String) -> Bool {
        let lower = path.lowercased()
        if lower.hasSuffix(".mjs") || lower.hasSuffix(".mts") { return true }
        if lower.hasSuffix(".cjs") || lower.hasSuffix(".cts") { return false }
        // Check nearest package.json `"type": "module"` within sandboxRoot
        var dir = (path as NSString).deletingLastPathComponent
        while true {
            let pkgPath = (dir as NSString).appendingPathComponent("package.json")
            if let data = FileManager.default.contents(atPath: pkgPath),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let typeVal = json["type"] as? String
            {
                if typeVal == "module" { return true }
                if typeVal == "commonjs" { return false }
                break
            }
            if dir == sandboxRoot || dir == "/" || dir.isEmpty { break }
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir || parent.isEmpty { break }
            dir = parent
        }
        // Heuristic for .js/.ts without explicit package.json type
        return source.range(of: #"(?:^|\n)\s*(?:import\s+|export\s+)"#, options: .regularExpression) != nil
    }

    private func evaluateMockFactory(
        _ entry: MockEntry,
        specifier: String,
        fromFile: String,
        cacheKey: String,
        in ctx: JSContext
    ) -> JSValue? {
        if let cached = moduleCache[cacheKey] {
            return cached.objectForKeyedSubscript("exports")
        }
        let result: JSValue
        switch entry {
        case .resolved(let resolvedExports):
            result = resolvedExports
        case .factory(let factory):
            if factory.isNull || factory.isUndefined {
                if let actual = importActual(specifier: specifier, fromFile: fromFile),
                   let autoMocked = ctx.objectForKeyedSubscript("__vaAutoMockObject")?.call(withArguments: [actual])
                {
                    result = autoMocked
                } else {
                    result = JSValue(newObjectIn: ctx) ?? factory
                }
            } else if ctx.evaluateScript("(function(v){ return typeof v === 'function'; })")?.call(withArguments: [factory])?.toBool() == true {
                let syncActualBlock: @convention(block) () -> JSValue = { [weak self] in
                    guard let self, let currentCtx = self.session.context else { return JSValue() }
                    return self.importActual(specifier: specifier, fromFile: fromFile) ?? JSValue(undefinedIn: currentCtx)
                }
                let importOriginalFn = ctx.evaluateScript("""
                (function(syncActual) {
                    return function importOriginal() {
                        return Promise.resolve().then(syncActual);
                    };
                })
                """)?.call(withArguments: [JSValue(object: syncActualBlock, in: ctx) as Any])

                let rawResult: JSValue = factory.call(withArguments: importOriginalFn.map { [$0 as Any] } ?? [])
                    ?? JSValue(undefinedIn: ctx)
                if ctx.exception != nil {
                    return rawResult
                }
                let isThenable = ctx.evaluateScript("(function(v){ return Boolean(v && (typeof v === 'object' || typeof v === 'function') && typeof v.then === 'function'); })")?
                    .call(withArguments: [rawResult as Any])?.toBool() == true
                if isThenable,
                   let box = ctx.evaluateScript("""
                   (function(p) {
                       var box = { settled: false, ok: false, value: undefined, error: undefined };
                       Promise.resolve(p).then(
                           function(v) { box.settled = true; box.ok = true; box.value = v; },
                           function(e) { box.settled = true; box.ok = false; box.error = e; }
                       );
                       return box;
                   })
                   """)?.call(withArguments: [rawResult as Any])
                {
                    var ticks = 0
                    while box.objectForKeyedSubscript("settled")?.toBool() != true && ticks < 64 {
                        _ = ctx.evaluateScript("void 0")
                        ticks += 1
                    }
                    if box.objectForKeyedSubscript("settled")?.toBool() == true {
                        if box.objectForKeyedSubscript("ok")?.toBool() == true {
                            result = box.objectForKeyedSubscript("value") ?? JSValue(undefinedIn: ctx)
                        } else {
                            let errMsg = box.objectForKeyedSubscript("error")?.toString()
                                ?? "Async mock factory rejected for '\(specifier)'"
                            session.throwJS(errMsg)
                            return JSValue(undefinedIn: ctx)
                        }
                    } else {
                        session.throwJS("Async mock factory for '\(specifier)' did not settle within 64 microtask ticks")
                        return JSValue(undefinedIn: ctx)
                    }
                } else {
                    result = rawResult
                }
            } else {
                result = factory
            }
        }
        if let moduleObj = JSValue(newObjectIn: ctx) {
            moduleObj.setObject(result, forKeyedSubscript: "exports" as NSString)
            moduleObj.setObject(true, forKeyedSubscript: "loaded" as NSString)
            moduleCache[cacheKey] = moduleObj
        }
        return result
    }

    private func compileToWorkerCJS(source: String, filename: String) -> (code: String, hasTopLevelAwait: Bool)? {
        let shouldHoistMocks = (session.testRunnerBridge != nil)
        let output: JSTransformOutput
        if shouldHoistMocks {
            output = compiler.transformModuleEx(
                source: source,
                filename: filename,
                mode: .workerCJS,
                hoistMocks: true,
                jsxRuntime: nil,
                defineJSON: nil
            )
        } else {
            output = compiler.transform(source: source, filename: filename, mode: .workerCJS)
        }
        if output.exitCode != 0 {
            let msg = output.error ?? "Transform failed for '\(filename)'"
            session.throwJS(msg)
            return nil
        }
        if compiler is NoOpJSModuleCompiler {
            let hasTLA = FallbackScriptTransformer.hasTopLevelAwait(source)
                || (shouldHoistMocks && output.code.contains("globalThis.__vaFlushAsyncMocks"))
            return (output.code, hasTLA)
        }
        var hasTLA = false
        if let exportsJSON = output.exportsJSON,
           let data = exportsJSON.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let flag = json["hasTopLevelAwait"] as? Bool
        {
            hasTLA = flag
        }
        return (FallbackScriptTransformer.rewriteDynamicImportsAndMeta(output.code), hasTLA)
    }

    // MARK: - Helpers

    private func makeRequireFunction(fromFile: String, isRequireContext: Bool = true) -> JSValue {
        guard let ctx = session.context else { return JSValue() }

        let requireBlock: @convention(block) (String) -> JSValue = { [weak self] specifier in
            guard let self, let ctx = self.session.context else { return JSValue() }
            return self.require(specifier: specifier, fromFile: fromFile, isRequireContext: isRequireContext) ?? JSValue(undefinedIn: ctx)
        }

        let resolveBlock: @convention(block) (String) -> String = { [weak self] specifier in
            guard let self else { return specifier }
            do {
                return try self.resolveSpecifier(specifier, fromFile: fromFile, isRequireContext: isRequireContext)
            } catch {
                self.session.throwJS(error.localizedDescription)
                return ""
            }
        }

        ctx.setObject(requireBlock, forKeyedSubscript: "__vaTmpReqImpl" as NSString)
        ctx.setObject(resolveBlock, forKeyedSubscript: "__vaTmpReqResolve" as NSString)
        let created = ctx.evaluateScript("__vaMakeRequire(__vaTmpReqImpl, __vaTmpReqResolve)")
            ?? JSValue(undefinedIn: ctx)
            ?? JSValue()
        ctx.setObject(JSValue(undefinedIn: ctx), forKeyedSubscript: "__vaTmpReqImpl" as NSString)
        ctx.setObject(JSValue(undefinedIn: ctx), forKeyedSubscript: "__vaTmpReqResolve" as NSString)
        return created
    }

    private func makeImportMeta(filename: String, dirname: String, isMain: Bool) -> JSValue {
        guard let ctx = session.context, let meta = JSValue(newObjectIn: ctx) else { return JSValue() }
        meta.setObject("file://" + filename, forKeyedSubscript: "url" as NSString)
        meta.setObject(session.env, forKeyedSubscript: "env" as NSString)
        meta.setObject(dirname, forKeyedSubscript: "dir" as NSString)
        meta.setObject(dirname, forKeyedSubscript: "dirname" as NSString)
        meta.setObject(filename, forKeyedSubscript: "path" as NSString)
        meta.setObject(filename, forKeyedSubscript: "filename" as NSString)
        meta.setObject((filename as NSString).lastPathComponent, forKeyedSubscript: "file" as NSString)
        meta.setObject(isMain, forKeyedSubscript: "main" as NSString)
        let resolveBlock: @convention(block) (String) -> String = { [weak self] specifier in
            guard let self else { return specifier }
            do {
                let resolved = try self.resolveSpecifier(specifier, fromFile: filename, isRequireContext: false)
                return resolved.hasPrefix("/") ? "file://" + resolved : resolved
            } catch {
                self.session.throwJS(error.localizedDescription)
                return ""
            }
        }
        meta.setObject(resolveBlock, forKeyedSubscript: "resolve" as NSString)
        return meta
    }

    private func makeDynamicImport(fromFile: String) -> JSValue {
        guard let ctx = session.context else { return JSValue() }
        let dynBlock: @convention(block) (String) -> JSValue = { [weak self] specifier in
            guard let self, let ctx = self.session.context else { return JSValue() }
            return self.dynamicImportEntry(specifier: specifier, fromFile: fromFile) ?? JSValue(undefinedIn: ctx)
        }
        guard let maker = ctx.objectForKeyedSubscript("__vaMakeDynamicImport") else {
            return JSValue(undefinedIn: ctx) ?? JSValue()
        }
        ctx.setObject(dynBlock, forKeyedSubscript: "__vaTmpDynImpl" as NSString)
        let dyn = maker.call(withArguments: [ctx.objectForKeyedSubscript("__vaTmpDynImpl") as Any])
        ctx.setObject(JSValue(undefinedIn: ctx), forKeyedSubscript: "__vaTmpDynImpl" as NSString)
        return dyn ?? JSValue(undefinedIn: ctx) ?? JSValue()
    }

    private func mockKeys(for specifier: String, fromFile: String) -> [String] {
        if NodeBuiltins.builtinSpecifiers.contains(specifier) || specifier == "bun:test" || specifier == "vitest" || specifier == "@jest/globals" {
            return [specifier]
        }
        var keys: [String] = []
        let isBare = !specifier.hasPrefix(".") && !specifier.hasPrefix("/")
        if isBare {
            keys.append(specifier)
        }
        if let resolvedReq = try? resolveSpecifier(specifier, fromFile: fromFile, isRequireContext: true),
           !keys.contains(resolvedReq)
        {
            keys.append(resolvedReq)
        }
        if let resolvedEsm = try? resolveSpecifier(specifier, fromFile: fromFile, isRequireContext: false),
           !keys.contains(resolvedEsm)
        {
            keys.append(resolvedEsm)
        }
        return keys.isEmpty ? [specifier] : keys
    }

    // MARK: - Module Resolution (FFI + Pure-Swift Fallback)

    func resolveConditionsList(isRequireContext: Bool) -> [String] {
        var base: [String] = []
        if let extra = session.resolveConditions, !extra.isEmpty {
            base.append(contentsOf: extra)
        }
        if session.invokedTool != "node" {
            base.append("bun")
        }
        base.append("node")
        base.append(isRequireContext ? "require" : "import")
        base.append("default")
        return base
    }

    func resolveSpecifier(_ specifier: String, fromFile: String, isRequireContext: Bool = true) throws -> String {
        if NodeBuiltins.builtinSpecifiers.contains(specifier) || specifier == "bun:test" || specifier == "vitest" || specifier == "@jest/globals" {
            return specifier
        }

        let safeFrom: String
        switch session.sandbox.resolvePath(fromFile, relativeTo: session.cwd) {
        case let .success(safe):
            safeFrom = safe
        case let .failure(err):
            throw err
        }

        let assetSuffix: String
        let strippedSpecifier: String
        if specifier.hasSuffix("?url") {
            assetSuffix = "?url"
            strippedSpecifier = String(specifier.dropLast(4))
        } else if specifier.hasSuffix("?raw") {
            assetSuffix = "?raw"
            strippedSpecifier = String(specifier.dropLast(4))
        } else if specifier.hasSuffix("?inline") {
            assetSuffix = "?inline"
            strippedSpecifier = String(specifier.dropLast(7))
        } else {
            assetSuffix = ""
            strippedSpecifier = specifier
        }

        let effectiveSpecifier = applyTestAlias(strippedSpecifier)
        let conditions = resolveConditionsList(isRequireContext: isRequireContext)
        let fromDir = (safeFrom as NSString).deletingLastPathComponent
        let cacheKey = "\(isRequireContext ? "req" : "imp")|\(fromDir)|\(conditions.joined(separator: ","))|\(effectiveSpecifier)\(assetSuffix)"
        if let cached = resolutionCache[cacheKey] {
            return cached
        }

        let tsconfigPath = findNearestTsconfig(fromFile: safeFrom)
        let options = JSResolveOptions(
            conditions: conditions,
            mainFields: isRequireContext ? ["main", "module"] : ["module", "main"],
            extensions: Self.probeExtensions,
            tsconfigPath: tsconfigPath,
            aliases: session.testAliases
        )

        if let ffiResolved = compiler.resolve(specifier: effectiveSpecifier, fromFile: safeFrom, options: options) {
            switch session.sandbox.resolvePath(ffiResolved, relativeTo: session.cwd) {
            case let .success(safe):
                let result = safe + assetSuffix
                resolutionCache[cacheKey] = result
                return result
            case let .failure(err):
                throw err
            }
        }

        guard let fallback = fallbackResolve(
            specifier: effectiveSpecifier,
            fromFile: safeFrom,
            tsconfigPath: tsconfigPath,
            conditions: conditions
        ) else {
            throw ModuleResolutionError.notFound(specifier: specifier, fromFile: fromFile)
        }

        switch session.sandbox.resolvePath(fallback, relativeTo: session.cwd) {
        case let .success(safe):
            let result = safe + assetSuffix
            resolutionCache[cacheKey] = result
            return result
        case let .failure(err):
            throw err
        }
    }

    private func applyTestAlias(_ specifier: String) -> String {
        guard !session.testAliases.isEmpty else { return specifier }
        if let exact = session.testAliases[specifier] {
            return exact
        }
        for (pattern, target) in session.testAliases.sorted(by: { $0.key.count > $1.key.count }) {
            if pattern.hasSuffix("*"), target.hasSuffix("*") {
                let prefix = String(pattern.dropLast())
                if specifier.hasPrefix(prefix) {
                    let rest = String(specifier.dropFirst(prefix.count))
                    return String(target.dropLast()) + rest
                }
            } else if pattern.hasSuffix("/"), specifier.hasPrefix(pattern) {
                let rest = String(specifier.dropFirst(pattern.count))
                let sep = target.hasSuffix("/") ? "" : "/"
                return target + sep + rest
            } else if specifier.hasPrefix(pattern + "/") {
                let rest = String(specifier.dropFirst(pattern.count))
                return target + rest
            }
        }
        return specifier
    }

    private func findNearestTsconfig(fromFile: String) -> String? {
        let fm = FileManager.default
        var currentDir = (fromFile as NSString).deletingLastPathComponent
        let root = session.sandbox.resolvedRoot

        while true {
            let candidate = (currentDir as NSString).appendingPathComponent("tsconfig.json")
            if fm.fileExists(atPath: candidate) {
                return candidate
            }
            if currentDir == root || currentDir == "/" || currentDir.isEmpty {
                break
            }
            let parent = (currentDir as NSString).deletingLastPathComponent
            if parent == currentDir { break }
            currentDir = parent
        }
        return nil
    }

    private func fallbackResolve(
        specifier: String,
        fromFile: String,
        tsconfigPath: String?,
        conditions: [String]
    ) -> String? {
        let fromDir = (fromFile as NSString).deletingLastPathComponent

        // 0. package.json `#imports` subpath imports
        if specifier.hasPrefix("#") {
            if let matched = resolvePackageImports(
                specifier: specifier,
                fromDir: fromDir,
                tsconfigPath: tsconfigPath,
                conditions: conditions
            ) {
                return matched
            }
            return nil
        }

        // 1. Relative or absolute file path
        if specifier == "." || specifier == ".."
            || specifier.hasPrefix("./") || specifier.hasPrefix("../") || specifier.hasPrefix("/")
        {
            let basePath = specifier.hasPrefix("/")
                ? specifier
                : (fromDir as NSString).appendingPathComponent(specifier)
            return probeFileOrDirectory(at: basePath, conditions: conditions)
        }

        // 2. tsconfig.json paths aliases
        if let tsconfigPath,
           let matched = resolveViaTsconfig(specifier: specifier, tsconfigPath: tsconfigPath, conditions: conditions)
        {
            return matched
        }

        // 3. node_modules lookup walking up to sandboxRoot
        let (pkgName, subpath) = splitPackageSpecifier(specifier)
        let safeShimName = pkgName
            .replacingOccurrences(of: "/", with: "__")
            .replacingOccurrences(of: ":", with: "__")

        var searchDir = fromDir
        let root = session.sandbox.resolvedRoot
        while true {
            let nmDir = (searchDir as NSString).appendingPathComponent("node_modules")
            let pkgDir = (nmDir as NSString).appendingPathComponent(pkgName)
            if FileManager.default.fileExists(atPath: pkgDir) {
                if let resolved = resolvePackageDirectory(pkgDir: pkgDir, subpath: subpath, conditions: conditions) {
                    return resolved
                }
            }
            let shimDir = ((nmDir as NSString).appendingPathComponent(".vibearbor-shims") as NSString)
                .appendingPathComponent(safeShimName)
            if FileManager.default.fileExists(atPath: shimDir) {
                if let resolved = resolvePackageDirectory(pkgDir: shimDir, subpath: subpath, conditions: conditions) {
                    return resolved
                }
            }

            if searchDir == root || searchDir == "/" || searchDir.isEmpty {
                break
            }
            let parent = (searchDir as NSString).deletingLastPathComponent
            if parent == searchDir { break }
            searchDir = parent
        }

        return nil
    }

    private func resolvePackageImports(
        specifier: String,
        fromDir: String,
        tsconfigPath: String?,
        conditions: [String]
    ) -> String? {
        var searchDir = fromDir
        let root = session.sandbox.resolvedRoot
        while true {
            let pkgJSONPath = (searchDir as NSString).appendingPathComponent("package.json")
            if let data = FileManager.default.contents(atPath: pkgJSONPath),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            {
                if let importsMap = json["imports"] {
                    if let target = resolveExportsEntry(exports: importsMap, key: specifier, conditions: conditions) {
                        if target == "." || target == ".."
                            || target.hasPrefix("./") || target.hasPrefix("../") || target.hasPrefix("/")
                        {
                            let full = (searchDir as NSString).appendingPathComponent(target)
                            if let probed = probeFileOrDirectory(at: full, conditions: conditions) {
                                return probed
                            }
                        } else {
                            return fallbackResolve(
                                specifier: target,
                                fromFile: (searchDir as NSString).appendingPathComponent("package.json"),
                                tsconfigPath: tsconfigPath,
                                conditions: conditions
                            )
                        }
                    }
                    return nil
                }
            }
            if searchDir == root || searchDir == "/" || searchDir.isEmpty {
                break
            }
            let parent = (searchDir as NSString).deletingLastPathComponent
            if parent == searchDir { break }
            searchDir = parent
        }
        return nil
    }

    private func resolveViaTsconfig(specifier: String, tsconfigPath: String, conditions: [String]) -> String? {
        guard let raw = try? String(contentsOfFile: tsconfigPath, encoding: .utf8) else { return nil }
        let cleaned = Self.stripJSONCommentsAndTrailingCommas(raw)
        guard let data = cleaned.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let compilerOpts = json["compilerOptions"] as? [String: Any]
        else { return nil }

        let tsconfigDir = (tsconfigPath as NSString).deletingLastPathComponent
        let baseURLRel = compilerOpts["baseUrl"] as? String
        let baseDir = baseURLRel.map { ($0 as NSString).isAbsolutePath ? $0 : (tsconfigDir as NSString).appendingPathComponent($0) } ?? tsconfigDir

        if let paths = compilerOpts["paths"] as? [String: [String]] {
            // Sort exact matches first, then longest prefix wildcard
            let sortedPatterns = paths.keys.sorted { lhs, rhs in
                let lhsWild = lhs.contains("*")
                let rhsWild = rhs.contains("*")
                if lhsWild != rhsWild { return !lhsWild }
                return lhs.count > rhs.count
            }

            for pattern in sortedPatterns {
                guard let targets = paths[pattern] else { continue }
                if let starIdx = pattern.firstIndex(of: "*") {
                    let prefix = String(pattern[..<starIdx])
                    let suffix = String(pattern[pattern.index(after: starIdx)...])
                    if specifier.hasPrefix(prefix), specifier.hasSuffix(suffix),
                       specifier.count >= prefix.count + suffix.count
                    {
                        let start = specifier.index(specifier.startIndex, offsetBy: prefix.count)
                        let end = specifier.index(specifier.endIndex, offsetBy: -suffix.count)
                        let matched = String(specifier[start..<end])
                        for target in targets {
                            let expanded = target.replacingOccurrences(of: "*", with: matched)
                            let candidate = (baseDir as NSString).appendingPathComponent(expanded)
                            if let resolved = probeFileOrDirectory(at: candidate, conditions: conditions) {
                                return resolved
                            }
                        }
                    }
                } else if specifier == pattern {
                    for target in targets {
                        let candidate = (baseDir as NSString).appendingPathComponent(target)
                        if let resolved = probeFileOrDirectory(at: candidate, conditions: conditions) {
                            return resolved
                        }
                    }
                }
            }
        }

        if baseURLRel != nil {
            let candidate = (baseDir as NSString).appendingPathComponent(specifier)
            if let resolved = probeFileOrDirectory(at: candidate, conditions: conditions) {
                return resolved
            }
        }

        return nil
    }

    private func resolvePackageDirectory(
        pkgDir: String,
        subpath: String?,
        conditions: [String],
        visitedPkgDirs: Set<String> = []
    ) -> String? {
        let normalizedPkgDir = (try? SandboxPolicy.normalize(pkgDir)) ?? pkgDir
        if subpath == nil, visitedPkgDirs.contains(normalizedPkgDir) {
            return probeDirectoryIndexOnly(at: normalizedPkgDir)
        }
        var nextVisited = visitedPkgDirs
        if subpath == nil {
            nextVisited.insert(normalizedPkgDir)
        }

        let pkgJSONPath = (normalizedPkgDir as NSString).appendingPathComponent("package.json")
        if let data = FileManager.default.contents(atPath: pkgJSONPath),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            if let exports = json["exports"] {
                let key = subpath.map { "./\($0)" } ?? "."
                if let target = resolveExportsEntry(exports: exports, key: key, conditions: conditions) {
                    let full = (normalizedPkgDir as NSString).appendingPathComponent(target)
                    if let probed = probeFileOrDirectory(at: full, conditions: conditions, visitedPkgDirs: nextVisited) {
                        return probed
                    }
                }
            }

            if subpath == nil {
                let entryFields = conditions.contains("import") ? ["module", "main"] : ["main", "module"]
                for field in entryFields {
                    if let entry = json[field] as? String, !entry.isEmpty {
                        let full = (normalizedPkgDir as NSString).appendingPathComponent(entry)
                        if let probed = probeFileOrDirectory(at: full, conditions: conditions, visitedPkgDirs: nextVisited) {
                            return probed
                        }
                    }
                }
            }
        }

        if let subpath {
            let full = (normalizedPkgDir as NSString).appendingPathComponent(subpath)
            return probeFileOrDirectory(at: full, conditions: conditions, visitedPkgDirs: nextVisited)
        }
        return probeDirectoryIndexOnly(at: normalizedPkgDir)
    }

    private func resolveExportsEntry(exports: Any, key: String, conditions: [String]) -> String? {
        if let str = exports as? String {
            return key == "." ? str : nil
        }
        guard let dict = exports as? [String: Any] else { return nil }

        // If keys start with "." or "#", treat as subpath map; otherwise condition map for "."
        let isSubpathMap = dict.keys.contains { $0.hasPrefix(".") || $0.hasPrefix("#") }
        if isSubpathMap {
            if let direct = dict[key] {
                return resolveExportsCondition(direct, conditions: conditions)
            }
            let wildcardPatterns = dict.keys
                .filter { $0.contains("*") }
                .sorted { $0.count > $1.count }
            for pattern in wildcardPatterns {
                guard let val = dict[pattern] else { continue }
                if let starIdx = pattern.firstIndex(of: "*") {
                    let prefix = String(pattern[..<starIdx])
                    let suffix = String(pattern[pattern.index(after: starIdx)...])
                    if key.hasPrefix(prefix), key.hasSuffix(suffix), key.count >= prefix.count + suffix.count {
                        let start = key.index(key.startIndex, offsetBy: prefix.count)
                        let end = key.index(key.endIndex, offsetBy: -suffix.count)
                        let wildcard = String(key[start..<end])
                        if let resolved = resolveExportsCondition(val, conditions: conditions) {
                            return resolved.replacingOccurrences(of: "*", with: wildcard)
                        }
                    }
                }
            }
            return nil
        } else if key == "." {
            return resolveExportsCondition(dict, conditions: conditions)
        }
        return nil
    }

    private func resolveExportsCondition(_ value: Any, conditions: [String]) -> String? {
        if let str = value as? String {
            return str
        }
        if let arr = value as? [Any] {
            for item in arr {
                if let hit = resolveExportsCondition(item, conditions: conditions) { return hit }
            }
            return nil
        }
        guard let dict = value as? [String: Any] else { return nil }
        for cond in conditions {
            if let entry = dict[cond], let resolved = resolveExportsCondition(entry, conditions: conditions) {
                return resolved
            }
        }
        return nil
    }

    private func probeDirectoryIndexOnly(at normalizedDir: String) -> String? {
        let fm = FileManager.default
        for ext in Self.probeExtensions {
            let indexCandidate = (normalizedDir as NSString).appendingPathComponent("index" + ext)
            var idxDir: ObjCBool = false
            if fm.fileExists(atPath: indexCandidate, isDirectory: &idxDir), !idxDir.boolValue {
                return indexCandidate
            }
        }
        return nil
    }

    private func probeFileOrDirectory(
        at rawPath: String,
        conditions: [String],
        visitedPkgDirs: Set<String> = []
    ) -> String? {
        let fm = FileManager.default
        let normalized = (try? SandboxPolicy.normalize(rawPath)) ?? rawPath

        var isDir: ObjCBool = false
        if fm.fileExists(atPath: normalized, isDirectory: &isDir), !isDir.boolValue {
            return normalized
        }

        // TypeScript ESM extension remapping: .js -> .ts/.tsx/.mts, .jsx -> .tsx/.ts, .mjs -> .mts/.ts
        let lower = normalized.lowercased()
        let tsFallbacks: [String]
        if lower.hasSuffix(".js") {
            let stem = String(normalized.dropLast(3))
            tsFallbacks = [stem + ".ts", stem + ".tsx", stem + ".mts"]
        } else if lower.hasSuffix(".jsx") {
            let stem = String(normalized.dropLast(4))
            tsFallbacks = [stem + ".tsx", stem + ".ts"]
        } else if lower.hasSuffix(".mjs") {
            let stem = String(normalized.dropLast(4))
            tsFallbacks = [stem + ".mts", stem + ".ts"]
        } else {
            tsFallbacks = []
        }
        for candidate in tsFallbacks {
            var candDir: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &candDir), !candDir.boolValue {
                return candidate
            }
        }

        for ext in Self.probeExtensions {
            let candidate = normalized + ext
            var candDir: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &candDir), !candDir.boolValue {
                return candidate
            }
        }

        if fm.fileExists(atPath: normalized, isDirectory: &isDir), isDir.boolValue {
            let pkgJSON = (normalized as NSString).appendingPathComponent("package.json")
            if fm.fileExists(atPath: pkgJSON),
               !visitedPkgDirs.contains(normalized),
               let fromPkg = resolvePackageDirectory(
                   pkgDir: normalized,
                   subpath: nil,
                   conditions: conditions,
                   visitedPkgDirs: visitedPkgDirs
               )
            {
                return fromPkg
            }
            if let indexMatch = probeDirectoryIndexOnly(at: normalized) {
                return indexMatch
            }
        }

        return nil
    }

    private func splitPackageSpecifier(_ specifier: String) -> (pkgName: String, subpath: String?) {
        let parts = specifier.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if specifier.hasPrefix("@"), parts.count >= 2 {
            let pkg = "\(parts[0])/\(parts[1])"
            let rest = parts.dropFirst(2).joined(separator: "/")
            return (pkg, rest.isEmpty ? nil : rest)
        }
        let pkg = parts.first ?? specifier
        let rest = parts.dropFirst().joined(separator: "/")
        return (pkg, rest.isEmpty ? nil : rest)
    }

    private static func stripJSONCommentsAndTrailingCommas(_ raw: String) -> String {
        let chars = Array(raw)
        let n = chars.count
        var noComments: [Character] = []
        var i = 0
        while i < n {
            let c = chars[i]
            if c == "\"" {
                noComments.append(c)
                i += 1
                while i < n {
                    noComments.append(chars[i])
                    if chars[i] == "\\" && i + 1 < n {
                        i += 1
                        noComments.append(chars[i])
                    } else if chars[i] == "\"" {
                        i += 1
                        break
                    }
                    i += 1
                }
                continue
            }
            if c == "/" && i + 1 < n && chars[i + 1] == "/" {
                i += 2
                while i < n && chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/" && i + 1 < n && chars[i + 1] == "*" {
                i += 2
                while i + 1 < n && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i = min(n, i + 2)
                continue
            }
            noComments.append(c)
            i += 1
        }

        // Remove trailing commas before `}` or `]` outside strings
        let str = String(noComments)
        guard let regex = try? NSRegularExpression(pattern: #",(\s*[}\]])"#) else {
            return str
        }
        return regex.stringByReplacingMatches(
            in: str,
            range: NSRange(location: 0, length: str.utf16.count),
            withTemplate: "$1"
        )
    }

    private static let moduleHelperJS = """
    function __vaMakeRequire(impl, resolveImpl) {
        function req(specifier) {
            return impl(String(specifier));
        }
        req.resolve = function(specifier) {
            return resolveImpl(String(specifier));
        };
        req.cache = {};
        return req;
    }
    function __vaMakeDynamicImport(dynImpl) {
        return function(specifier) {
            return new Promise(function(resolve, reject) {
                try {
                    var entry = dynImpl(String(specifier));
                    if (entry && entry.promise && typeof entry.promise.then === "function") {
                        entry.promise.then(function() {
                            resolve(entry.exports);
                        }, reject);
                    } else if (entry && Object.prototype.hasOwnProperty.call(entry, "exports")) {
                        resolve(entry.exports);
                    } else {
                        resolve(entry);
                    }
                } catch (err) {
                    reject(err);
                }
            });
        };
    }
    """

    private static func unsupportedDesktopPackageMessage(for specifier: String) -> String? {
        let lower = specifier.lowercased()
        if lower == "remotion" || lower.hasPrefix("@remotion/") {
            return "'\(specifier)' requires desktop native Remotion/FFmpeg binaries and is outside the iPadOS sandbox runtime scope."
        }
        if lower == "ffmpeg" || lower == "ffmpeg-static" || lower == "fluent-ffmpeg" || lower == "@ffmpeg-installer/ffmpeg" {
            return "'\(specifier)' requires desktop native ffmpeg binaries and is outside the iPadOS sandbox runtime scope."
        }
        if lower == "playwright" || lower == "@playwright/test" || lower == "playwright-core" || lower == "puppeteer" {
            return "'\(specifier)' requires headless desktop browsers and is outside the iPadOS sandbox runtime scope."
        }
        if lower == "docker" || lower == "dockerode" {
            return "'\(specifier)' requires Docker daemon / containers and is outside the iPadOS sandbox runtime scope."
        }
        return nil
    }
}

enum ModuleResolutionError: Error, LocalizedError, Sendable {
    case notFound(specifier: String, fromFile: String)

    var errorDescription: String? {
        switch self {
        case let .notFound(specifier, fromFile):
            return "Cannot find module '\(specifier)' from '\(fromFile)'"
        }
    }
}

// MARK: - Pure-Swift Fallback TS/ESM Transformer (macOS & NoOpJSModuleCompiler)

/// Pure-Swift TypeScript erasure and ESM-to-CJS live-binding transformer used when `VibeArborRuntimeFFI` (`oxc`) is not linked.
enum FallbackScriptTransformer {
    static func transformToWorkerCJS(source: String, filename: String) -> String {
        let tsStripped = ModuleLoader.isTypeScriptFilename(filename)
            ? stripTypeScriptSyntax(source)
            : source
        let lowered = lowerESMToWorkerCJS(tsStripped)
        return rewriteDynamicImportsAndMeta(lowered)
    }

    /// Pure-Swift top-level `await` detector matching `oxc_engine::TopLevelAwaitDetector` semantics
    /// (does not descend into `function`, arrow functions, or class `static {}` blocks).
    static func hasTopLevelAwait(_ source: String) -> Bool {
        let chars = Array(source)
        let n = chars.count
        var i = 0
        var braceDepth = 0
        var parenDepth = 0
        // Each entry records the braceDepth (or parenDepth for single-expr arrow) of a function/static scope.
        var functionBraceScopes: [Int] = []
        var arrowExprParenDepths: [Int] = []
        var pendingFunctionParenDepths: [Int] = []
        var pendingArrowAfterCloseParen = false
        var arrowPendingExprStart = false

        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                arrowPendingExprStart = false
                i = skipped
                continue
            }

            let c = chars[i]
            if c == "(" {
                parenDepth += 1
                arrowPendingExprStart = false
                i += 1
                continue
            }
            if c == ")" {
                parenDepth = max(0, parenDepth - 1)
                if let pendingDepth = pendingFunctionParenDepths.last, parenDepth == pendingDepth {
                    let nextIdx = skipWhitespace(chars, from: i + 1)
                    if nextIdx < n && chars[nextIdx] == "{" {
                        // handled at `{`
                    } else if nextIdx + 1 < n && chars[nextIdx] == "=" && chars[nextIdx + 1] == ">" {
                        pendingArrowAfterCloseParen = true
                        pendingFunctionParenDepths.removeLast()
                    } else {
                        // Not a function/arrow header (e.g. `async(1); { await x; }`)
                        pendingFunctionParenDepths.removeLast()
                    }
                }
                while let topP = arrowExprParenDepths.last, parenDepth < topP {
                    arrowExprParenDepths.removeLast()
                }
                arrowPendingExprStart = false
                i += 1
                continue
            }
            if c == "=" && i + 1 < n && chars[i + 1] == ">" {
                let afterArrow = skipWhitespace(chars, from: i + 2)
                if afterArrow < n && chars[afterArrow] == "{" {
                    if pendingFunctionParenDepths.last != parenDepth {
                        pendingFunctionParenDepths.append(parenDepth)
                    }
                    arrowPendingExprStart = false
                } else {
                    arrowExprParenDepths.append(parenDepth)
                    arrowPendingExprStart = true
                }
                pendingArrowAfterCloseParen = false
                i += 2
                continue
            }
            if c == "{" {
                braceDepth += 1
                if pendingFunctionParenDepths.last == parenDepth || pendingArrowAfterCloseParen {
                    functionBraceScopes.append(braceDepth)
                    if pendingFunctionParenDepths.last == parenDepth {
                        pendingFunctionParenDepths.removeLast()
                    }
                    pendingArrowAfterCloseParen = false
                }
                arrowPendingExprStart = false
                i += 1
                continue
            }
            if c == "}" {
                while let topB = functionBraceScopes.last, braceDepth <= topB {
                    functionBraceScopes.removeLast()
                }
                braceDepth = max(0, braceDepth - 1)
                while let topP = arrowExprParenDepths.last, parenDepth < topP {
                    arrowExprParenDepths.removeLast()
                }
                arrowPendingExprStart = false
                i += 1
                continue
            }
            if c == ";" {
                while let topPending = pendingFunctionParenDepths.last, topPending >= parenDepth {
                    pendingFunctionParenDepths.removeLast()
                }
                if !arrowExprParenDepths.isEmpty {
                    arrowExprParenDepths.removeAll()
                    arrowPendingExprStart = false
                }
            } else if c == "," && !arrowExprParenDepths.isEmpty {
                arrowExprParenDepths.removeAll()
                arrowPendingExprStart = false
            } else if c == "\n" && !arrowExprParenDepths.isEmpty && !arrowPendingExprStart {
                arrowExprParenDepths.removeAll()
            } else if !c.isWhitespace {
                arrowPendingExprStart = false
            }

            if isIdentStart(c) {
                var j = i + 1
                while j < n && isIdentCont(chars[j]) { j += 1 }
                let word = String(chars[i..<j])
                let prevDot = i > 0 && chars[i - 1] == "."

                if !prevDot {
                    if word == "function" {
                        if pendingFunctionParenDepths.last != parenDepth {
                            pendingFunctionParenDepths.append(parenDepth)
                        }
                    } else if word == "static" {
                        let nextIdx = skipWhitespace(chars, from: j)
                        if nextIdx < n && chars[nextIdx] == "{" {
                            if pendingFunctionParenDepths.last != parenDepth {
                                pendingFunctionParenDepths.append(parenDepth)
                            }
                        }
                    } else if word == "async" {
                        // `async name(...) {` or `async x => ...` or `async (...) => ...`
                        let nextIdx = skipWhitespace(chars, from: j)
                        if nextIdx < n && (isIdentStart(chars[nextIdx]) || chars[nextIdx] == "(") {
                            if pendingFunctionParenDepths.last != parenDepth {
                                pendingFunctionParenDepths.append(parenDepth)
                            }
                        }
                    } else if word == "await", functionBraceScopes.isEmpty, arrowExprParenDepths.isEmpty {
                        let nextIdx = skipWhitespace(chars, from: j)
                        let isObjKey = nextIdx < n && chars[nextIdx] == ":"
                        if !isObjKey {
                            return true
                        }
                    }
                }
                i = j
                continue
            }

            i += 1
        }
        return false
    }

    /// Rewrites remaining `import(...)` and `import.meta` outside strings/comments to `__vaDynamicImport(...)` / `__vaImportMeta`.
    static func rewriteDynamicImportsAndMeta(_ source: String) -> String {
        let chars = Array(source)
        let n = chars.count
        var out: [Character] = []
        var i = 0

        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                out.append(contentsOf: chars[i..<skipped])
                i = skipped
                continue
            }

            if matchesKeyword(chars, at: i, keyword: "import") {
                let prevIsDot = i > 0 && chars[i - 1] == "."
                if !prevIsDot {
                    let afterImport = skipWhitespace(chars, from: i + 6)
                    if afterImport < n && chars[afterImport] == "(" {
                        out.append(contentsOf: "__vaDynamicImport")
                        i += 6
                        continue
                    }
                    if i + 11 <= n && String(chars[i..<(i + 11)]) == "import.meta" {
                        let afterMeta = i + 11
                        if afterMeta >= n || !isIdentCont(chars[afterMeta]) {
                            out.append(contentsOf: "__vaImportMeta")
                            i += 11
                            continue
                        }
                    }
                }
            }

            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    // MARK: - TypeScript Syntax Erasure

    static func stripTypeScriptSyntax(_ source: String) -> String {
        var result = stripTopLevelTypeDeclarations(source)
        result = stripInlineTypeAnnotations(result)
        return result
    }

    private static func stripTopLevelTypeDeclarations(_ source: String) -> String {
        let chars = Array(source)
        let n = chars.count
        var out: [Character] = []
        var i = 0

        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                out.append(contentsOf: chars[i..<skipped])
                i = skipped
                continue
            }

            let atStmtStart = i == 0 || chars[i - 1] == "\n" || chars[i - 1] == ";" || chars[i - 1] == " " || chars[i - 1] == "\t"
            if atStmtStart {
                if matchesKeyword(chars, at: i, keyword: "import") {
                    let j = skipWhitespace(chars, from: i + 6)
                    if matchesKeyword(chars, at: j, keyword: "type") {
                        let afterType = skipWhitespace(chars, from: j + 4)
                        if afterType < n && (chars[afterType] == "{" || chars[afterType] == "*" || isIdentStart(chars[afterType])) {
                            // Ensure it's not `import type from "..."`? Actually `import type Foo from ...` or `import type { ... }`
                            let stmtEnd = skipUntilStatementEnd(chars, from: i)
                            i = stmtEnd
                            continue
                        }
                    }
                } else if matchesKeyword(chars, at: i, keyword: "export") {
                    let j = skipWhitespace(chars, from: i + 6)
                    if matchesKeyword(chars, at: j, keyword: "interface") {
                        i = skipBalancedBlock(chars, from: j)
                        continue
                    }
                    if matchesKeyword(chars, at: j, keyword: "type") {
                        let afterType = skipWhitespace(chars, from: j + 4)
                        if afterType < n && (isIdentStart(chars[afterType]) || chars[afterType] == "{") {
                            i = skipTypeAliasOrReexport(chars, from: j)
                            continue
                        }
                    }
                } else if matchesKeyword(chars, at: i, keyword: "interface") {
                    let afterIface = skipWhitespace(chars, from: i + 9)
                    if afterIface < n && isIdentStart(chars[afterIface]) {
                        i = skipBalancedBlock(chars, from: i)
                        continue
                    }
                } else if matchesKeyword(chars, at: i, keyword: "type") {
                    let afterType = skipWhitespace(chars, from: i + 4)
                    if afterType < n && isIdentStart(chars[afterType]) {
                        // Confirm `=` follows name / generic params
                        if looksLikeTypeAlias(chars, from: afterType) {
                            i = skipTypeAliasOrReexport(chars, from: i)
                            continue
                        }
                    }
                } else if matchesKeyword(chars, at: i, keyword: "declare") {
                    let afterDec = skipWhitespace(chars, from: i + 7)
                    if afterDec < n && isIdentStart(chars[afterDec]) {
                        i = skipUntilStatementEnd(chars, from: i)
                        continue
                    }
                }
            }

            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    private static func looksLikeTypeAlias(_ chars: [Character], from nameStart: Int) -> Bool {
        var i = nameStart
        let n = chars.count
        while i < n && isIdentCont(chars[i]) { i += 1 }
        i = skipWhitespace(chars, from: i)
        if i < n && chars[i] == "<" {
            if let end = skipBalancedPair(chars, from: i, open: "<") {
                i = skipWhitespace(chars, from: end)
            }
        }
        return i < n && chars[i] == "="
    }

    private static func skipUntilStatementEnd(_ chars: [Character], from start: Int) -> Int {
        var i = start
        let n = chars.count
        var braceDepth = 0
        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                i = skipped
                continue
            }
            let c = chars[i]
            if c == "{" { braceDepth += 1 }
            else if c == "}" {
                braceDepth = max(0, braceDepth - 1)
                if braceDepth == 0 {
                    let next = skipWhitespace(chars, from: i + 1)
                    if next < n && chars[next] == ";" { return next + 1 }
                }
            } else if c == ";" && braceDepth == 0 {
                return i + 1
            } else if c == "\n" && braceDepth == 0 {
                return i + 1
            }
            i += 1
        }
        return n
    }

    private static func stripInlineTypeAnnotations(_ source: String) -> String {
        var result = source

        // Variable declarations: `(const|let|var) ident: Type (=|;|\n)`
        let varPattern = #"\b(const|let|var)\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*:\s*[^=;{}()\r\n]+(?==(?!>)|[;\r\n]|$)"#
        result = replaceOutsideLiterals(in: result, pattern: varPattern) { match, ns in
            let full = ns.substring(with: match.range)
            if let colonIdx = full.firstIndex(of: ":") {
                return String(full[..<colonIdx])
            }
            return full
        }

        // Function return types: `): ReturnType {` or `): ReturnType =>`
        let retPattern = #"\)\s*:\s*[A-Za-z_$][A-Za-z0-9_$<>\[\]|&\s,\.?]*(?=\s*(?:\{|=>))"#
        result = replaceOutsideLiterals(in: result, pattern: retPattern) { _, _ in ")" }

        // Parameter types only inside genuine parameter lists (never inside object literals)
        result = stripParameterTypeAnnotations(result)

        // Function generic params: `function foo<T, U>(` -> `function foo(`
        let fnGenericPattern = #"(\bfunction\s+[A-Za-z_$][A-Za-z0-9_$]*)\s*<[^<>()\n]+>(?=\s*\()"#
        result = replaceOutsideLiterals(in: result, pattern: fnGenericPattern) { match, ns in
            ns.substring(with: match.range(at: 1))
        }

        // `as Type` assertions
        result = stripAsAssertions(result)
        return result
    }

    private static func stripParameterTypeAnnotations(_ source: String) -> String {
        let chars = Array(source)
        let n = chars.count
        var out: [Character] = []
        var i = 0

        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                out.append(contentsOf: chars[i..<skipped])
                i = skipped
                continue
            }

            if chars[i] == "(", let closeIdx = findMatchingParen(chars, openIdx: i) {
                if isParameterListParen(chars: chars, openIdx: i, closeIdx: closeIdx) {
                    out.append("(")
                    let inner = stripTypesInParameterSlice(Array(chars[(i + 1)..<closeIdx]))
                    out.append(contentsOf: inner)
                    out.append(")")
                    i = closeIdx + 1
                    continue
                }
            }

            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    private static func findMatchingParen(_ chars: [Character], openIdx: Int) -> Int? {
        var i = openIdx
        let n = chars.count
        var depth = 0
        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                i = skipped
                continue
            }
            if chars[i] == "(" { depth += 1 }
            else if chars[i] == ")" {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return nil
    }

    private static func isParameterListParen(chars: [Character], openIdx: Int, closeIdx: Int) -> Bool {
        let n = chars.count
        let afterClose = skipWhitespace(chars, from: closeIdx + 1)
        if afterClose + 1 < n && chars[afterClose] == "=" && chars[afterClose + 1] == ">" {
            return true
        }
        if afterClose < n && chars[afterClose] == "{" {
            // Confirm not `if (...) {`, `while (...) {`, `for (...) {`, `switch (...) {`, `catch (...) {`
            let prevIdent = previousWord(chars: chars, before: openIdx)
            if prevIdent == "if" || prevIdent == "while" || prevIdent == "for" || prevIdent == "switch" || prevIdent == "catch" || prevIdent == "with" {
                return false
            }
            return true
        }
        // Also `function foo(...)` or `function(...)`
        if let prevWord = previousWord(chars: chars, before: openIdx) {
            if prevWord == "function" { return true }
            if let beforePrev = previousWordStart(chars: chars, before: openIdx),
               previousWord(chars: chars, before: beforePrev) == "function"
            {
                return true
            }
        }
        return false
    }

    private static func previousWord(chars: [Character], before idx: Int) -> String? {
        var j = idx - 1
        while j >= 0 && chars[j].isWhitespace { j -= 1 }
        if j < 0 || !isIdentCont(chars[j]) { return nil }
        let end = j + 1
        while j >= 0 && isIdentCont(chars[j]) { j -= 1 }
        return String(chars[(j + 1)..<end])
    }

    private static func previousWordStart(chars: [Character], before idx: Int) -> Int? {
        var j = idx - 1
        while j >= 0 && chars[j].isWhitespace { j -= 1 }
        if j < 0 || !isIdentCont(chars[j]) { return nil }
        while j >= 0 && isIdentCont(chars[j]) { j -= 1 }
        return j + 1
    }

    private static func stripTypesInParameterSlice(_ slice: [Character]) -> [Character] {
        let n = slice.count
        var out: [Character] = []
        var i = 0
        var depthParen = 0
        var depthBrace = 0
        var depthBracket = 0
        var depthAngle = 0

        while i < n {
            if let skipped = skipLiteralOrComment(slice, at: i) {
                out.append(contentsOf: slice[i..<skipped])
                i = skipped
                continue
            }

            let c = slice[i]
            if c == "(" { depthParen += 1 }
            else if c == ")" { depthParen = max(0, depthParen - 1) }
            else if c == "{" { depthBrace += 1 }
            else if c == "}" { depthBrace = max(0, depthBrace - 1) }
            else if c == "[" { depthBracket += 1 }
            else if c == "]" { depthBracket = max(0, depthBracket - 1) }
            else if c == "<" { depthAngle += 1 }
            else if c == ">" { depthAngle = max(0, depthAngle - 1) }

            let atTopParam = depthParen == 0 && depthBrace == 0 && depthBracket == 0 && depthAngle == 0
            if atTopParam && (c == "?" || c == ":") {
                // Check if `?` is followed by `:` or `,` or end (optional param `x?: T` or `x?`)
                if c == "?" {
                    let next = skipWhitespace(slice, from: i + 1)
                    if next < n && slice[next] == ":" {
                        i = next
                    } else if next >= n || slice[next] == "," {
                        i += 1
                        continue
                    } else {
                        out.append(c)
                        i += 1
                        continue
                    }
                }

                // Now `slice[i] == ":"` -> skip type expression until `,` or `=` at depth 0
                i += 1
                var tParen = 0
                var tBrace = 0
                var tBracket = 0
                var tAngle = 0
                while i < n {
                    if let skipped = skipLiteralOrComment(slice, at: i) {
                        i = skipped
                        continue
                    }
                    let tc = slice[i]
                    if tc == "(" { tParen += 1 }
                    else if tc == ")" { tParen = max(0, tParen - 1) }
                    else if tc == "{" { tBrace += 1 }
                    else if tc == "}" { tBrace = max(0, tBrace - 1) }
                    else if tc == "[" { tBracket += 1 }
                    else if tc == "]" { tBracket = max(0, tBracket - 1) }
                    else if tc == "<" { tAngle += 1 }
                    else if tc == ">" { tAngle = max(0, tAngle - 1) }
                    else if tParen == 0 && tBrace == 0 && tBracket == 0 && tAngle == 0 {
                        if tc == "," {
                            break
                        }
                        if tc == "=" {
                            // Keep `=` unless it's `=>` inside function type `(x) => void`
                            if i + 1 < n && slice[i + 1] == ">" {
                                i += 2
                                continue
                            }
                            out.append(" ")
                            break
                        }
                    }
                    i += 1
                }
                continue
            }

            out.append(c)
            i += 1
        }
        return out
    }

    private static func stripAsAssertions(_ source: String) -> String {
        let chars = Array(source)
        let n = chars.count
        var out: [Character] = []
        var i = 0
        var inImportOrExportAlias = false
        var braceDepth = 0

        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                out.append(contentsOf: chars[i..<skipped])
                i = skipped
                continue
            }

            let c = chars[i]
            let atStmtStart = i == 0 || chars[i - 1] == "\n" || chars[i - 1] == ";" || chars[i - 1] == " " || chars[i - 1] == "\t"
            if atStmtStart && braceDepth == 0 {
                if matchesKeyword(chars, at: i, keyword: "import") {
                    inImportOrExportAlias = true
                } else if matchesKeyword(chars, at: i, keyword: "export") {
                    let afterExp = skipWhitespace(chars, from: i + 6)
                    if afterExp < n && (chars[afterExp] == "{" || chars[afterExp] == "*") {
                        inImportOrExportAlias = true
                    }
                }
            }

            if c == "{" { braceDepth += 1 }
            else if c == "}" { braceDepth = max(0, braceDepth - 1) }
            if (c == ";" || c == "\n") && braceDepth == 0 {
                inImportOrExportAlias = false
            }

            if !inImportOrExportAlias,
               matchesKeyword(chars, at: i, keyword: "as"),
               i > 0,
               chars[i - 1].isWhitespace || chars[i - 1] == ")" || chars[i - 1] == "]" || chars[i - 1] == "}"
            {
                let afterAs = i + 2
                if afterAs < n, chars[afterAs].isWhitespace {
                    let typeStart = skipWhitespace(chars, from: afterAs)
                    if let typeEnd = skipTypeExpression(chars, from: typeStart) {
                        while let last = out.last, last == " " || last == "\t" {
                            out.removeLast()
                        }
                        i = typeEnd
                        continue
                    }
                }
            }

            out.append(c)
            i += 1
        }
        return String(out)
    }

    // MARK: - ESM -> Worker CJS Lowering

    struct ImportBinding {
        let tempVar: String
        let importedProp: String? // nil for namespace import
    }

    private static func lowerESMToWorkerCJS(_ source: String) -> String {
        let lines = splitTopLevelStatements(source)
        var importStmts: [String] = []
        var exportGetters: [(exported: String, expr: String)] = []
        var bodyParts: [String] = []
        var importBindings: [String: ImportBinding] = [:]

        var needToESM = false
        var needExportStar = false
        var hasExports = false
        var impCounter = 0

        for stmt in lines {
            let trimmed = stmt.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                bodyParts.append(stmt)
                continue
            }

            // 1. `import ...`
            if trimmed.hasPrefix("import"),
               trimmed.count > 6,
               let nextCh = trimmed.dropFirst(6).first,
               nextCh.isWhitespace || nextCh == "\"" || nextCh == "'" || nextCh == "{" || nextCh == "*"
            {
                if let parsed = parseImportStatement(trimmed, counter: &impCounter) {
                    needToESM = needToESM || parsed.needsToESM
                    importStmts.append(parsed.jsStatement)
                    for (local, binding) in parsed.bindings {
                        importBindings[local] = binding
                    }
                    continue
                }
            }

            // 2. `export ...`
            if trimmed.hasPrefix("export"),
               trimmed.count > 6,
               let nextCh = trimmed.dropFirst(6).first,
               nextCh.isWhitespace || nextCh == "{" || nextCh == "*"
            {
                hasExports = true
                if let parsed = parseExportStatement(stmt, trimmed: trimmed, counter: &impCounter) {
                    needToESM = needToESM || parsed.needsToESM
                    needExportStar = needExportStar || parsed.needsExportStar
                    importStmts.append(contentsOf: parsed.importStmts)
                    exportGetters.append(contentsOf: parsed.getters)
                    if !parsed.bodyCode.isEmpty {
                        bodyParts.append(parsed.bodyCode)
                    }
                    continue
                }
            }

            bodyParts.append(stmt)
        }

        if importStmts.isEmpty && !hasExports {
            return source
        }

        var bodyCode = bodyParts.joined()
        if !importBindings.isEmpty {
            bodyCode = rewriteImportedIdentifiers(in: bodyCode, bindings: importBindings)
        }

        var header: [String] = []
        if needToESM {
            header.append("""
            function __toESM(mod) {
              if (mod && mod.__esModule && Object.prototype.hasOwnProperty.call(mod, "default")) return mod;
              const ns = { __esModule: true, default: mod };
              if (mod && (typeof mod === "object" || typeof mod === "function")) {
                if (!Object.prototype.hasOwnProperty.call(ns, "__vaCjsTarget")) {
                  Object.defineProperty(ns, "__vaCjsTarget", { value: mod });
                }
                for (const k of Object.keys(mod)) {
                  if (k !== "default" && k !== "__esModule" && !Object.prototype.hasOwnProperty.call(ns, k)) {
                    Object.defineProperty(ns, k, { enumerable: true, configurable: true, get: () => mod[k], set: (v) => { mod[k] = v; } });
                  }
                }
              }
              return ns;
            }
            """)
        }
        if needExportStar {
            header.append("""
            function __exportStar(fromMod, toExports) {
              if (!fromMod || (typeof fromMod !== "object" && typeof fromMod !== "function")) return;
              for (const k of Object.keys(fromMod)) {
                if (k !== "default" && k !== "__esModule" && !Object.prototype.hasOwnProperty.call(toExports, k)) {
                  Object.defineProperty(toExports, k, { enumerable: true, configurable: true, get: () => fromMod[k] });
                }
              }
            }
            """)
        }
        if hasExports {
            header.append("Object.defineProperty(exports, \"__esModule\", { value: true });")
        }
        for (exported, rawExpr) in exportGetters {
            let resolvedExpr: String
            if let binding = importBindings[rawExpr] {
                resolvedExpr = bindingExpr(binding)
            } else {
                resolvedExpr = rawExpr
            }
            let keyLit = jsonStringLiteral(exported) ?? "\"\""
            header.append("Object.defineProperty(exports, \(keyLit), { enumerable: true, configurable: true, get: () => \(resolvedExpr) });")
        }

        header.append(contentsOf: importStmts)
        header.append(bodyCode)
        return header.joined(separator: "\n")
    }

    struct ParsedImport {
        let jsStatement: String
        let bindings: [String: ImportBinding]
        let needsToESM: Bool
    }

    static func parseImportStatement(_ trimmed: String, counter: inout Int) -> ParsedImport? {
        // Side-effect import: `import "mod";`
        if let m = matchRegex(#"^import\s+["']([^"']+)["']\s*;?$"#, in: trimmed), m.count == 2 {
            let lit = jsonStringLiteral(m[1]) ?? "\"\""
            return ParsedImport(jsStatement: "require(\(lit));", bindings: [:], needsToESM: false)
        }

        // Split `import <clause> from "<spec>"`
        guard let fromMatch = matchRegex(#"^import\s+([\s\S]+?)\s+from\s+["']([^"']+)["']\s*;?$"#, in: trimmed),
              fromMatch.count == 3
        else { return nil }

        let clause = fromMatch[1].trimmingCharacters(in: .whitespacesAndNewlines)
        let spec = fromMatch[2]
        let specLit = jsonStringLiteral(spec) ?? "\"\""

        let tmp = "__vibearbor_imp_\(counter)"
        counter += 1
        var bindings: [String: ImportBinding] = [:]

        // Check if `clause` has `{ ... }` or `* as ns` or default
        let remainder = clause
        if let braceStart = remainder.firstIndex(of: "{"),
           let braceEnd = remainder.lastIndex(of: "}")
        {
            let before = remainder[..<braceStart].trimmingCharacters(in: CharacterSet(charactersIn: ", \t\n\r"))
            if !before.isEmpty && isSimpleIdent(before) {
                bindings[before] = ImportBinding(tempVar: tmp, importedProp: "default")
            }
            let rawInner = String(remainder[remainder.index(after: braceStart)..<braceEnd])
            let inner = stripCommentsFromSpecifierList(rawInner)
            for rawSpec in inner.split(separator: ",") {
                var item = rawSpec.trimmingCharacters(in: .whitespacesAndNewlines)
                if item.isEmpty { continue }
                if item.hasPrefix("type ") { continue }
                if item.hasPrefix("type\t") { continue }
                let parts = item.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                if parts.count == 3 && parts[1] == "as" {
                    bindings[parts[2]] = ImportBinding(tempVar: tmp, importedProp: parts[0])
                } else if parts.count == 1 {
                    item = parts[0]
                    bindings[item] = ImportBinding(tempVar: tmp, importedProp: item)
                }
            }
        } else if let starRange = remainder.range(of: #"\*\s*as\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, options: .regularExpression) {
            let before = remainder[..<starRange.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: ", \t\n\r"))
            if !before.isEmpty && isSimpleIdent(before) {
                bindings[before] = ImportBinding(tempVar: tmp, importedProp: "default")
            }
            let nsPart = String(remainder[starRange])
            if let nsName = nsPart.split(whereSeparator: { $0.isWhitespace }).last {
                bindings[String(nsName)] = ImportBinding(tempVar: tmp, importedProp: nil)
            }
        } else if isSimpleIdent(remainder) {
            bindings[remainder] = ImportBinding(tempVar: tmp, importedProp: "default")
        }

        return ParsedImport(
            jsStatement: "const \(tmp) = __toESM(require(\(specLit)));",
            bindings: bindings,
            needsToESM: true
        )
    }

    private static func stripCommentsFromSpecifierList(_ raw: String) -> String {
        let withoutBlock = raw.replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: " ", options: .regularExpression)
        return withoutBlock.replacingOccurrences(of: #"//[^\r\n]*"#, with: "", options: .regularExpression)
    }

    struct ParsedExport {
        let importStmts: [String]
        let getters: [(String, String)]
        let bodyCode: String
        let needsToESM: Bool
        let needsExportStar: Bool
    }

    static func parseExportStatement(_ raw: String, trimmed: String, counter: inout Int) -> ParsedExport? {
        // `export * from "mod";`
        if let m = matchRegex(#"^export\s+\*\s+from\s+["']([^"']+)["']\s*;?$"#, in: trimmed), m.count == 2 {
            let lit = jsonStringLiteral(m[1]) ?? "\"\""
            return ParsedExport(
                importStmts: [],
                getters: [],
                bodyCode: "__exportStar(require(\(lit)), exports);\n",
                needsToESM: false,
                needsExportStar: true
            )
        }

        // `export * as ns from "mod";`
        if let m = matchRegex(#"^export\s+\*\s+as\s+([A-Za-z_$][A-Za-z0-9_$]*)\s+from\s+["']([^"']+)["']\s*;?$"#, in: trimmed), m.count == 3 {
            let tmp = "__vibearbor_ns_\(counter)"
            counter += 1
            let lit = jsonStringLiteral(m[2]) ?? "\"\""
            return ParsedExport(
                importStmts: ["const \(tmp) = __toESM(require(\(lit)));"],
                getters: [(m[1], tmp)],
                bodyCode: "",
                needsToESM: true,
                needsExportStar: false
            )
        }

        // `export { a, b as c } from "mod";`
        if let m = matchRegex(#"^export\s+\{([\s\S]*?)\}\s+from\s+["']([^"']+)["']\s*;?$"#, in: trimmed), m.count == 3 {
            let tmp = "__vibearbor_re_\(counter)"
            counter += 1
            let lit = jsonStringLiteral(m[2]) ?? "\"\""
            var getters: [(String, String)] = []
            let cleanInner = stripCommentsFromSpecifierList(m[1])
            for rawSpec in cleanInner.split(separator: ",") {
                let item = rawSpec.trimmingCharacters(in: .whitespacesAndNewlines)
                if item.isEmpty || item.hasPrefix("type ") { continue }
                let parts = item.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                if parts.count == 3 && parts[1] == "as" {
                    getters.append((parts[2], "\(tmp).\(parts[0])"))
                } else if parts.count == 1, let name = parts.first, isSimpleIdent(name) {
                    getters.append((name, "\(tmp).\(name)"))
                }
            }
            return ParsedExport(
                importStmts: ["const \(tmp) = __toESM(require(\(lit)));"],
                getters: getters,
                bodyCode: "",
                needsToESM: true,
                needsExportStar: false
            )
        }

        // `export { a, b as c };`
        if let m = matchRegex(#"^export\s+\{([\s\S]*?)\}\s*;?$"#, in: trimmed), m.count == 2 {
            var getters: [(String, String)] = []
            let cleanInner = stripCommentsFromSpecifierList(m[1])
            for rawSpec in cleanInner.split(separator: ",") {
                let item = rawSpec.trimmingCharacters(in: .whitespacesAndNewlines)
                if item.isEmpty || item.hasPrefix("type ") { continue }
                let parts = item.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                if parts.count == 3 && parts[1] == "as" {
                    let exported = parts[2].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    getters.append((exported, parts[0]))
                } else if parts.count == 1, let name = parts.first, isSimpleIdent(name) {
                    getters.append((name, name))
                }
            }
            return ParsedExport(
                importStmts: [],
                getters: getters,
                bodyCode: "",
                needsToESM: false,
                needsExportStar: false
            )
        }

        // `export default ...`
        if trimmed.range(of: #"^export\s+default\b"#, options: .regularExpression) != nil {
            let afterDefault = trimmed
                .replacingOccurrences(of: #"^export\s+default\s+"#, with: "", options: .regularExpression)
            let afterDefaultClean = afterDefault
                .replacingOccurrences(of: #"^(?:(?:/\*[\s\S]*?\*/|//[^\r\n]*\r?\n|\s)+)"#, with: "", options: .regularExpression)
            if let fnMatch = matchRegex(#"^(?:async\s+)?function\*?\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, in: afterDefaultClean), fnMatch.count == 2 {
                return ParsedExport(
                    importStmts: [],
                    getters: [("default", fnMatch[1])],
                    bodyCode: afterDefault + "\n",
                    needsToESM: false,
                    needsExportStar: false
                )
            }
            if let clsMatch = matchRegex(#"^class\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, in: afterDefaultClean), clsMatch.count == 2 {
                return ParsedExport(
                    importStmts: [],
                    getters: [("default", clsMatch[1])],
                    bodyCode: afterDefault + "\n",
                    needsToESM: false,
                    needsExportStar: false
                )
            }
            let defaultName = "__vibearbor_default__"
            if afterDefaultClean.hasPrefix("function") {
                let namedFn = afterDefaultClean.replacingOccurrences(of: #"^function\s*\("#, with: "function \(defaultName)(", options: .regularExpression)
                return ParsedExport(
                    importStmts: [],
                    getters: [("default", defaultName)],
                    bodyCode: namedFn + "\n",
                    needsToESM: false,
                    needsExportStar: false
                )
            }
            return ParsedExport(
                importStmts: [],
                getters: [("default", defaultName)],
                bodyCode: "const \(defaultName) = \(afterDefault)\n",
                needsToESM: false,
                needsExportStar: false
            )
        }

        // `export function / async function / class / const / let / var`
        let strippedExport = raw.replacingOccurrences(of: #"^(\s*)export\s+"#, with: "$1", options: .regularExpression)
        let afterExportTrimmed = trimmed
            .replacingOccurrences(of: #"^export\s+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^(?:(?:/\*[\s\S]*?\*/|//[^\r\n]*\r?\n|\s)+)"#, with: "", options: .regularExpression)
        var names: [String] = []
        if let fnMatch = matchRegex(#"^(?:async\s+)?function\*?\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, in: afterExportTrimmed), fnMatch.count == 2 {
            names.append(fnMatch[1])
        } else if let clsMatch = matchRegex(#"^class\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, in: afterExportTrimmed), clsMatch.count == 2 {
            names.append(clsMatch[1])
        } else if let varMatch = matchRegex(#"^(?:const|let|var)\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, in: afterExportTrimmed), varMatch.count == 2 {
            names.append(varMatch[1])
        } else if let destructMatch = matchRegex(#"^(?:const|let|var)\s+[\{\[]([^\}\]]+)[\}\]]"#, in: afterExportTrimmed), destructMatch.count == 2 {
            for part in destructMatch[1].split(separator: ",") {
                let clean = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if let colon = clean.firstIndex(of: ":") {
                    let target = clean[clean.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if isSimpleIdent(target) { names.append(target) }
                } else {
                    let ident = clean.split(separator: "=").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
                    if isSimpleIdent(ident) { names.append(ident) }
                }
            }
        }

        let getters = names.map { ($0, $0) }
        return ParsedExport(
            importStmts: [],
            getters: getters,
            bodyCode: strippedExport,
            needsToESM: false,
            needsExportStar: false
        )
    }

    static func rewriteImportedIdentifiers(in source: String, bindings: [String: ImportBinding]) -> String {
        let chars = Array(source)
        let n = chars.count
        var out: [Character] = []
        var i = 0

        var delimStack: [Character] = []
        var braceDepth = 0
        var parenDepth = 0
        var shadowScopes: [(depth: Int, isFunc: Bool, names: Set<String>)] = [(0, true, [])]
        var arrowExprShadows: [(parenDepth: Int, delimCount: Int, names: Set<String>)] = []
        var parenIdentsStack: [[String]] = []
        var parenIsParamListStack: [Bool] = []
        var braceIsDestructuringParamStack: [Bool] = []
        var pendingParamNames: Set<String> = []
        var pendingFuncScopeOnNextBrace = false

        var activeDeclKind: String? = nil // "var" | "let" | "const" | "function" | "class"
        var activeDeclBaseDelimCount = 0
        var lastCodeTail: [Character] = [] // non-whitespace, non-comment characters only

        func pushCodeChar(_ ch: Character) {
            lastCodeTail.append(ch)
            if lastCodeTail.count > 4 {
                lastCodeTail.removeFirst(lastCodeTail.count - 4)
            }
        }

        func isMemberDot() -> Bool {
            guard lastCodeTail.last == "." else { return false }
            if lastCodeTail.suffix(3).elementsEqual([".", ".", "."]) {
                return false
            }
            return true
        }

        func isShadowed(_ name: String) -> Bool {
            for scope in shadowScopes where scope.names.contains(name) {
                return true
            }
            for arrowScope in arrowExprShadows where arrowScope.names.contains(name) {
                return true
            }
            return false
        }

        func addShadow(_ name: String, isVar: Bool) {
            if isVar {
                for idx in stride(from: shadowScopes.count - 1, through: 0, by: -1) {
                    if shadowScopes[idx].isFunc {
                        shadowScopes[idx].names.insert(name)
                        return
                    }
                }
            }
            shadowScopes[shadowScopes.count - 1].names.insert(name)
        }

        let nonParamKeywords: Set<String> = [
            "await", "break", "case", "catch", "class", "const", "continue", "debugger",
            "default", "delete", "do", "else", "export", "extends", "false", "finally",
            "for", "function", "if", "import", "in", "instanceof", "let", "new", "null",
            "of", "return", "super", "switch", "this", "throw", "true", "try", "typeof",
            "var", "void", "while", "with", "yield",
        ]

        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                let firstChar = chars[i]
                let isComment = firstChar == "/" && i + 1 < n && (chars[i + 1] == "/" || chars[i + 1] == "*")
                if !isComment {
                    pushCodeChar("0")
                }
                out.append(contentsOf: chars[i..<skipped])
                i = skipped
                continue
            }

            let c = chars[i]

            if c == "(" {
                parenDepth += 1
                delimStack.append("(")
                parenIdentsStack.append([])
                var isParamParen = activeDeclKind == "function"
                if !isParamParen, let closeIdx = findMatchingParen(chars, openIdx: i) {
                    isParamParen = isParameterListParen(chars: chars, openIdx: i, closeIdx: closeIdx)
                        || previousWord(chars: chars, before: i) == "catch"
                }
                parenIsParamListStack.append(isParamParen)
                if activeDeclKind == "function" || activeDeclKind == "class" {
                    activeDeclKind = nil
                }
                pushCodeChar(c)
                out.append(c)
                i += 1
                continue
            }

            if c == ")" {
                parenDepth = max(0, parenDepth - 1)
                if delimStack.last == "(" { delimStack.removeLast() }
                let groupIdents = parenIdentsStack.popLast() ?? []
                _ = parenIsParamListStack.popLast()
                while let topArrow = arrowExprShadows.last,
                      parenDepth < topArrow.parenDepth || delimStack.count < topArrow.delimCount
                {
                    arrowExprShadows.removeLast()
                }
                let nextIdx = skipWhitespace(chars, from: i + 1)
                if nextIdx + 1 < n && chars[nextIdx] == "=" && chars[nextIdx + 1] == ">" {
                    pendingParamNames.formUnion(groupIdents)
                    pendingFuncScopeOnNextBrace = true
                } else if nextIdx < n && chars[nextIdx] == "{" {
                    pendingParamNames.formUnion(groupIdents)
                    pendingFuncScopeOnNextBrace = true
                }
                pushCodeChar(c)
                out.append(c)
                i += 1
                continue
            }

            if c == "[" {
                delimStack.append("[")
                pushCodeChar(c)
                out.append(c)
                i += 1
                continue
            }

            if c == "]" {
                if delimStack.last == "[" { delimStack.removeLast() }
                pushCodeChar(c)
                out.append(c)
                i += 1
                continue
            }

            if c == "{" {
                let enclosingIsDestructuringParam: Bool
                if parenIsParamListStack.last == true {
                    let prevCode = lastCodeTail.last
                    if delimStack.last == "(" {
                        enclosingIsDestructuringParam = (prevCode == "(" || prevCode == ",")
                    } else if delimStack.last == "{" || delimStack.last == "[" {
                        enclosingIsDestructuringParam = braceIsDestructuringParamStack.last == true && prevCode != "="
                    } else {
                        enclosingIsDestructuringParam = false
                    }
                } else {
                    enclosingIsDestructuringParam = false
                }
                braceIsDestructuringParamStack.append(enclosingIsDestructuringParam)
                delimStack.append("{")
                braceDepth += 1
                if activeDeclKind == "function" || activeDeclKind == "class" {
                    activeDeclKind = nil
                }
                shadowScopes.append((depth: braceDepth, isFunc: pendingFuncScopeOnNextBrace, names: pendingParamNames))
                pendingParamNames.removeAll()
                pendingFuncScopeOnNextBrace = false
                pushCodeChar(c)
                out.append(c)
                i += 1
                continue
            }

            if c == "}" {
                if delimStack.last == "{" { delimStack.removeLast() }
                if !braceIsDestructuringParamStack.isEmpty { braceIsDestructuringParamStack.removeLast() }
                if delimStack.count < activeDeclBaseDelimCount {
                    activeDeclKind = nil
                }
                braceDepth = max(0, braceDepth - 1)
                while let last = shadowScopes.last, last.depth > braceDepth {
                    shadowScopes.removeLast()
                }
                while let topArrow = arrowExprShadows.last,
                      parenDepth < topArrow.parenDepth || delimStack.count < topArrow.delimCount
                {
                    arrowExprShadows.removeLast()
                }
                pushCodeChar(c)
                out.append(c)
                i += 1
                continue
            }

            if c == "=" && i + 1 < n && chars[i + 1] == ">" {
                let afterArrow = skipWhitespace(chars, from: i + 2)
                if afterArrow < n && chars[afterArrow] != "{" && !pendingParamNames.isEmpty {
                    arrowExprShadows.append((
                        parenDepth: parenDepth,
                        delimCount: delimStack.count,
                        names: pendingParamNames
                    ))
                    pendingParamNames.removeAll()
                    pendingFuncScopeOnNextBrace = false
                }
                pushCodeChar("=")
                pushCodeChar(">")
                out.append("=")
                out.append(">")
                i += 2
                continue
            }

            if c == "=" && delimStack.count == activeDeclBaseDelimCount {
                let nextC = (i + 1 < n) ? chars[i + 1] : "\0"
                let prevC = (i > 0) ? chars[i - 1] : "\0"
                if nextC != "=" && nextC != ">" && prevC != "!" && prevC != "<" && prevC != ">" {
                    activeDeclKind = nil
                }
            }

            if c == ";" {
                if delimStack.count <= activeDeclBaseDelimCount {
                    activeDeclKind = nil
                }
                while let topArrow = arrowExprShadows.last, delimStack.count <= topArrow.delimCount {
                    arrowExprShadows.removeLast()
                }
                pushCodeChar(c)
                out.append(c)
                i += 1
                continue
            }

            if c == "\n", activeDeclKind != nil, delimStack.count == activeDeclBaseDelimCount {
                let prev = lastCodeTail.last
                if let prev, prev != ",", prev != "{", prev != "[", !endsWithDeclKeyword(out) {
                    activeDeclKind = nil
                }
            }

            if c == "," {
                while let topArrow = arrowExprShadows.last, delimStack.count <= topArrow.delimCount {
                    arrowExprShadows.removeLast()
                }
            }

            if isIdentStart(c) {
                var j = i + 1
                while j < n && isIdentCont(chars[j]) { j += 1 }
                let ident = String(chars[i..<j])

                let prevNonWs = lastCodeTail.last
                let isMemberProp = isMemberDot()
                let nextNonWsIdx = skipWhitespace(chars, from: j)
                let isObjectKey = nextNonWsIdx < n && chars[nextNonWsIdx] == ":"

                if !isMemberProp && !isObjectKey {
                    if ident == "var" || ident == "let" || ident == "const" || ident == "function" || ident == "class" {
                        activeDeclKind = ident
                        activeDeclBaseDelimCount = delimStack.count
                        if ident == "function" {
                            pendingFuncScopeOnNextBrace = true
                        }
                        pushCodeChar("a")
                        out.append(contentsOf: ident)
                        i = j
                        continue
                    }

                    if (ident == "in" || ident == "of") && activeDeclKind != nil && delimStack.count == activeDeclBaseDelimCount {
                        activeDeclKind = nil
                    } else if let decl = activeDeclKind, !nonParamKeywords.contains(ident) {
                        addShadow(ident, isVar: decl == "var")
                        if decl == "function" || decl == "class" {
                            activeDeclKind = nil
                        }
                        pushCodeChar("a")
                        out.append(contentsOf: ident)
                        i = j
                        continue
                    }

                    if nextNonWsIdx + 1 < n && chars[nextNonWsIdx] == "=" && chars[nextNonWsIdx + 1] == ">" {
                        pendingParamNames.insert(ident)
                        pushCodeChar("a")
                        out.append(contentsOf: ident)
                        i = j
                        continue
                    }

                    let inDestructuringParamBrace = braceIsDestructuringParamStack.last == true
                    if !parenIdentsStack.isEmpty,
                       parenIsParamListStack.last == true,
                       !nonParamKeywords.contains(ident),
                       (delimStack.last == "(" && (prevNonWs == "(" || prevNonWs == ","))
                           || (inDestructuringParamBrace && (prevNonWs == "{" || prevNonWs == "[" || prevNonWs == "," || prevNonWs == ":"))
                    {
                        parenIdentsStack[parenIdentsStack.count - 1].append(ident)
                        pushCodeChar("a")
                        out.append(contentsOf: ident)
                        i = j
                        continue
                    }

                    if let binding = bindings[ident], !isShadowed(ident) {
                        let expr = bindingExpr(binding)
                        if nextNonWsIdx < n && chars[nextNonWsIdx] == "(", binding.importedProp != nil {
                            out.append(contentsOf: "(0, \(expr))")
                        } else if !inDestructuringParamBrace,
                                  isShorthandObjectProp(chars: chars, prevCodeChar: prevNonWs, identEnd: j, delimStack: delimStack)
                        {
                            out.append(contentsOf: "\(ident): \(expr)")
                        } else {
                            out.append(contentsOf: expr)
                        }
                        pushCodeChar("a")
                        i = j
                        continue
                    }
                }

                pushCodeChar("a")
                out.append(contentsOf: ident)
                i = j
                continue
            }

            if !c.isWhitespace {
                pushCodeChar(c)
            }
            out.append(c)
            i += 1
        }

        return String(out)
    }

    private static func isShorthandObjectProp(
        chars: [Character],
        prevCodeChar: Character?,
        identEnd: Int,
        delimStack: [Character]
    ) -> Bool {
        guard delimStack.last == "{" else { return false }
        let nextIdx = skipWhitespace(chars, from: identEnd)
        let next: Character? = nextIdx < chars.count ? chars[nextIdx] : nil
        return (prevCodeChar == "{" || prevCodeChar == ",") && (next == "," || next == "}")
    }

    private static func endsWithDeclKeyword(_ out: [Character]) -> Bool {
        let tail = String(out.suffix(24))
        let trimmed = tail.trimmingCharacters(in: .whitespacesAndNewlines)
        for kw in ["function", "class", "const", "let", "var"] {
            if trimmed.hasSuffix(kw) {
                let beforeIdx = trimmed.index(trimmed.endIndex, offsetBy: -kw.count)
                if beforeIdx == trimmed.startIndex || !isIdentCont(trimmed[trimmed.index(before: beforeIdx)]) {
                    return true
                }
            }
        }
        return false
    }

    private static func lastNonWhitespace(in chars: [Character]) -> Character? {
        for c in chars.reversed() where !c.isWhitespace {
            return c
        }
        return nil
    }

    static func bindingExpr(_ binding: ImportBinding) -> String {
        guard let prop = binding.importedProp else { return binding.tempVar }
        if isSimpleIdent(prop) {
            return "\(binding.tempVar).\(prop)"
        }
        let lit = jsonStringLiteral(prop) ?? "\"\""
        return "\(binding.tempVar)[\(lit)]"
    }

    /// Splits source into top-level statements preserving whitespace/newlines cleanly so multiline imports/exports are parsed intact.
    static func splitTopLevelStatements(_ source: String) -> [String] {
        let chars = Array(source)
        let n = chars.count
        var statements: [String] = []
        var stmtStart = 0
        var i = 0
        var parenDepth = 0
        var braceDepth = 0
        var bracketDepth = 0

        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) {
                i = skipped
                continue
            }
            let c = chars[i]
            switch c {
            case "(": parenDepth += 1
            case ")": parenDepth = max(0, parenDepth - 1)
            case "{": braceDepth += 1
            case "}": braceDepth = max(0, braceDepth - 1)
            case "[": bracketDepth += 1
            case "]": bracketDepth = max(0, bracketDepth - 1)
            case ";":
                if parenDepth == 0 && braceDepth == 0 && bracketDepth == 0 {
                    statements.append(String(chars[stmtStart...i]))
                    stmtStart = i + 1
                }
            case "\n":
                if parenDepth == 0 && braceDepth == 0 && bracketDepth == 0 {
                    let current = String(chars[stmtStart...i])
                    let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Keep multiline `import { ... } from ...` or `export { ... } from ...` together if `from` hasn't appeared yet
                    let needsMore = (trimmed.hasPrefix("import") && !trimmed.contains(" from ") && !trimmed.contains("\"") && !trimmed.contains("'"))
                        || (trimmed.hasPrefix("export") && trimmed.hasSuffix("from"))
                    if !needsMore {
                        statements.append(current)
                        stmtStart = i + 1
                    }
                }
            default:
                break
            }
            i += 1
        }
        if stmtStart < n {
            statements.append(String(chars[stmtStart..<n]))
        }
        return statements
    }

    // MARK: - Low-level Scanner Helpers

    static func matchRegex(_ pattern: String, in input: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = input as NSString
        guard let match = regex.firstMatch(in: input, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return (0..<match.numberOfRanges).map { idx in
            let r = match.range(at: idx)
            return r.location != NSNotFound ? ns.substring(with: r) : ""
        }
    }

    private static func replaceOutsideLiterals(
        in source: String,
        pattern: String,
        transform: (NSTextCheckingResult, NSString) -> String
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return source }
        let literalRanges = computeLiteralAndCommentRanges(source)
        let ns = source as NSString
        let matches = regex.matches(in: source, range: NSRange(location: 0, length: ns.length))
        if matches.isEmpty { return source }

        let mutable = NSMutableString(string: source)
        for match in matches.reversed() {
            let overlapsLiteral = literalRanges.contains { NSIntersectionRange($0, match.range).length > 0 }
            if overlapsLiteral { continue }
            let replacement = transform(match, ns)
            mutable.replaceCharacters(in: match.range, with: replacement)
        }
        return mutable as String
    }

    private static func computeLiteralAndCommentRanges(_ source: String) -> [NSRange] {
        let utf16 = Array(source.utf16)
        let n = utf16.count
        var ranges: [NSRange] = []
        var i = 0

        while i < n {
            let ch = utf16[i]
            if ch == 0x22 || ch == 0x27 || ch == 0x60 {
                let quote = ch
                let start = i
                i += 1
                while i < n {
                    if utf16[i] == 0x5C { i += 2; continue }
                    if utf16[i] == quote { i += 1; break }
                    i += 1
                }
                ranges.append(NSRange(location: start, length: i - start))
                continue
            }
            if ch == 0x2F && i + 1 < n && utf16[i + 1] == 0x2F {
                let start = i
                i += 2
                while i < n && utf16[i] != 0x0A { i += 1 }
                ranges.append(NSRange(location: start, length: i - start))
                continue
            }
            if ch == 0x2F && i + 1 < n && utf16[i + 1] == 0x2A {
                let start = i
                i += 2
                while i + 1 < n && !(utf16[i] == 0x2A && utf16[i + 1] == 0x2F) { i += 1 }
                i = min(n, i + 2)
                ranges.append(NSRange(location: start, length: i - start))
                continue
            }
            i += 1
        }
        return ranges
    }

    static func skipLiteralOrComment(_ chars: [Character], at i: Int) -> Int? {
        let n = chars.count
        let c = chars[i]
        if c == "\"" || c == "'" || c == "`" {
            var j = i + 1
            while j < n {
                if chars[j] == "\\" { j += 2; continue }
                if chars[j] == c { return j + 1 }
                j += 1
            }
            return n
        }
        if c == "/" && i + 1 < n && chars[i + 1] == "/" {
            var j = i + 2
            while j < n && chars[j] != "\n" { j += 1 }
            return j
        }
        if c == "/" && i + 1 < n && chars[i + 1] == "*" {
            var j = i + 2
            while j + 1 < n && !(chars[j] == "*" && chars[j + 1] == "/") { j += 1 }
            return min(n, j + 2)
        }
        if c == "/", i + 1 < n, chars[i + 1] != "/", chars[i + 1] != "*", isRegexLiteralStart(chars, at: i) {
            var j = i + 1
            var inCharClass = false
            while j < n {
                let rc = chars[j]
                if rc == "\n" || rc == "\r" {
                    return nil
                }
                if rc == "\\" {
                    if j + 1 >= n || chars[j + 1] == "\n" || chars[j + 1] == "\r" {
                        return nil
                    }
                    j += 2
                    continue
                }
                if rc == "[" {
                    inCharClass = true
                } else if rc == "]" && inCharClass {
                    inCharClass = false
                } else if rc == "/" && !inCharClass {
                    j += 1
                    while j < n && isIdentCont(chars[j]) { j += 1 }
                    return j
                }
                j += 1
            }
            return nil
        }
        return nil
    }

    private static func isRegexLiteralStart(_ chars: [Character], at slashIdx: Int) -> Bool {
        var j = slashIdx - 1
        while j >= 0 && chars[j].isWhitespace { j -= 1 }
        if j < 0 { return true }
        let prev = chars[j]
        if prev == "+" || prev == "-" {
            if j > 0 && chars[j - 1] == prev {
                return false
            }
            return true
        }
        if "=([{,;:?!&|^~*/%<>".contains(prev) {
            return true
        }
        if isIdentCont(prev) {
            var wordStart = j
            while wordStart > 0 && isIdentCont(chars[wordStart - 1]) {
                wordStart -= 1
            }
            let word = String(chars[wordStart...j])
            return [
                "return", "throw", "case", "typeof", "void", "delete",
                "in", "instanceof", "new", "await", "yield", "else", "do", "of",
            ].contains(word)
        }
        return false
    }

    private static func skipTypeExpression(_ chars: [Character], from start: Int) -> Int? {
        let n = chars.count
        var i = start
        guard i < n else { return nil }
        var matchedAny = false

        while i < n {
            let c = chars[i]
            if c == "{" || c == "(" || c == "[" {
                guard let end = skipBalancedPair(chars, from: i, open: c) else { break }
                i = end
                matchedAny = true
            } else if isIdentStart(c) {
                i += 1
                while i < n && (isIdentCont(chars[i]) || chars[i] == ".") { i += 1 }
                if i < n && chars[i] == "<" {
                    if let end = skipBalancedPair(chars, from: i, open: "<") { i = end }
                }
                matchedAny = true
            } else {
                break
            }

            while i + 1 < n && chars[i] == "[" && chars[i + 1] == "]" { i += 2 }
            let next = skipWhitespace(chars, from: i)
            if next < n && (chars[next] == "|" || chars[next] == "&") {
                i = skipWhitespace(chars, from: next + 1)
                continue
            }
            break
        }
        return matchedAny ? i : nil
    }

    private static func skipBalancedPair(_ chars: [Character], from start: Int, open: Character) -> Int? {
        let close: Character = switch open {
        case "{": "}"
        case "(": ")"
        case "[": "]"
        case "<": ">"
        default: "}"
        }
        var i = start
        let n = chars.count
        guard i < n, chars[i] == open else { return nil }
        var depth = 0
        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) { i = skipped; continue }
            if chars[i] == open { depth += 1 }
            else if chars[i] == close {
                depth -= 1
                if depth == 0 { return i + 1 }
            }
            i += 1
        }
        return nil
    }

    private static func skipBalancedBlock(_ chars: [Character], from start: Int) -> Int {
        var i = start
        let n = chars.count
        while i < n && chars[i] != "{" {
            if let skipped = skipLiteralOrComment(chars, at: i) { i = skipped } else { i += 1 }
        }
        if i >= n { return n }
        var depth = 0
        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) { i = skipped; continue }
            if chars[i] == "{" { depth += 1 }
            else if chars[i] == "}" {
                depth -= 1
                if depth == 0 { return i + 1 }
            }
            i += 1
        }
        return n
    }

    private static func skipTypeAliasOrReexport(_ chars: [Character], from start: Int) -> Int {
        var i = start
        let n = chars.count
        var braceDepth = 0
        while i < n {
            if let skipped = skipLiteralOrComment(chars, at: i) { i = skipped; continue }
            let c = chars[i]
            if c == "{" { braceDepth += 1 }
            else if c == "}" {
                braceDepth = max(0, braceDepth - 1)
                if braceDepth == 0 {
                    let next = skipWhitespace(chars, from: i + 1)
                    if next < n && chars[next] == ";" { return next + 1 }
                    return i + 1
                }
            } else if c == ";" && braceDepth == 0 {
                return i + 1
            } else if c == "\n" && braceDepth == 0 {
                let slice = String(chars[start..<i])
                if slice.contains("=") || slice.contains(" from ") {
                    let next = skipWhitespace(chars, from: i + 1)
                    if next >= n || (chars[next] != "|" && chars[next] != "&") {
                        return i
                    }
                }
            }
            i += 1
        }
        return n
    }

    private static func matchesKeyword(_ chars: [Character], at i: Int, keyword: String) -> Bool {
        if i > 0 && isIdentCont(chars[i - 1]) { return false }
        let k = Array(keyword)
        guard i + k.count <= chars.count else { return false }
        for idx in 0..<k.count where chars[i + idx] != k[idx] { return false }
        if i + k.count < chars.count && isIdentCont(chars[i + k.count]) { return false }
        return true
    }

    static func skipWhitespace(_ chars: [Character], from start: Int) -> Int {
        var i = start
        while i < chars.count && chars[i].isWhitespace { i += 1 }
        return i
    }

    static func isIdentStart(_ c: Character) -> Bool {
        c.isLetter || c == "_" || c == "$"
    }

    static func isIdentCont(_ c: Character) -> Bool {
        isIdentStart(c) || c.isNumber
    }

    static func isSimpleIdent(_ s: String) -> Bool {
        guard let first = s.first, isIdentStart(first) else { return false }
        return s.dropFirst().allSatisfy(isIdentCont)
    }

    static func jsonStringLiteral(_ value: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes]),
              let str = String(data: data, encoding: .utf8),
              str.count >= 2
        else { return nil }
        return String(str.dropFirst().dropLast())
    }
}
