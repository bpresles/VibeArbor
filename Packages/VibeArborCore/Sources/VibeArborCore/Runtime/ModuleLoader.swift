import Foundation
import JavaScriptCore
import VibeArborContracts

/// Multi-file ESM/CJS module loader and resolver backed by `any JSModuleCompiling` and `SandboxPolicy`.
final class ModuleLoader {
    private unowned let session: JSSession
    private let compiler: any JSModuleCompiling
    private var moduleCache: [String: JSValue] = [:]
    private var moduleMocks: [String: JSValue] = [:]
    private var entrypointPath: String?

    private static let probeExtensions = [".ts", ".tsx", ".mts", ".js", ".jsx", ".mjs", ".cjs", ".json"]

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
    }

    func registerModuleMock(specifier: String, fromFile: String, factory: JSValue) {
        let key = mockKey(for: specifier, fromFile: fromFile)
        moduleMocks[key] = factory
        moduleCache.removeValue(forKey: key)
    }

    func clearModuleMocks() {
        moduleMocks.removeAll()
    }

    func installRequireGlobal(on context: JSContext) {
        _ = context.evaluateScript(Self.moduleHelperJS)

        let resolveHook: @convention(block) (String, String) -> String = { [weak self] specifier, fromFile in
            guard let self else { return specifier }
            do {
                return try self.resolveSpecifier(specifier, fromFile: fromFile)
            } catch {
                self.session.throwJS(error.localizedDescription)
                return ""
            }
        }
        context.setObject(resolveHook, forKeyedSubscript: "__vaResolveModule" as NSString)

        let globalRequire = makeRequireFunction(fromFile: (session.cwd as NSString).appendingPathComponent("index.js"))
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
        let result = loadModule(atCanonicalPath: resolved)
        if let ctx = session.context, let exc = ctx.exception, session.lastError == nil, session.exitCode == nil {
            let msg = exc.toString() ?? "Unknown JavaScript exception"
            if !msg.contains(JSSession.processExitSentinelPrefix) {
                session.lastError = msg
            }
            ctx.exception = nil
        }
        return result
    }

    func evalInlineScript(source: String, filename: String) -> JSValue? {
        guard let ctx = session.context else { return nil }
        let transformed = compileToWorkerCJS(source: source, filename: filename)
        guard let code = transformed else { return nil }

        let dir = (filename as NSString).deletingLastPathComponent
        let req = makeRequireFunction(fromFile: filename)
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

        let wrapped = "(function(exports, require, module, __filename, __dirname, __vaImportMeta, __vaDynamicImport) {\n\(code)\n})"
        guard let fn = ctx.evaluateScript(wrapped, withSourceURL: URL(fileURLWithPath: filename)),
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
        moduleObj.setObject(true, forKeyedSubscript: "loaded" as NSString)
        return result
    }

    func require(specifier: String, fromFile: String) -> JSValue? {
        guard let ctx = session.context else { return nil }

        // Check DOM/Snapshot test warnings
        if specifier == "@testing-library/react" || specifier == "jsdom" || specifier == "happy-dom" {
            session.appendStderr("Warning: '\(specifier)' requires a browser DOM environment (DOM/snapshot tests are scheduled post-M8).\n")
        }

        // Check mock overrides first (exact specifier or resolved path)
        if let mockFactory = moduleMocks[specifier] {
            return evaluateMockFactory(mockFactory, cacheKey: specifier, in: ctx)
        }

        if let testRunner = session.testRunnerBridge,
           specifier == "bun:test" || specifier == "vitest"
        {
            return testRunner.testModuleExports(specifier: specifier, in: ctx)
        }

        if NodeBuiltins.builtinSpecifiers.contains(specifier) {
            let createReq: @convention(block) (String) -> JSValue = { [weak self] targetFile in
                guard let self else { return JSValue() }
                return self.makeRequireFunction(fromFile: targetFile)
            }
            if let builtin = NodeBuiltins.resolveBuiltinModule(specifier: specifier, session: session, createRequireFn: createReq) {
                return builtin
            }
        }

        if specifier == "bun:test" || specifier == "vitest" {
            let runner = TestRunner.installStub(on: ctx, session: session)
            return runner.testModuleExports(specifier: specifier, in: ctx)
        }

        let canonicalPath: String
        do {
            canonicalPath = try resolveSpecifier(specifier, fromFile: fromFile)
        } catch {
            if let scopeMessage = Self.unsupportedDesktopPackageMessage(for: specifier) {
                session.throwJS(scopeMessage)
            } else {
                session.throwJS(error.localizedDescription)
            }
            return JSValue(undefinedIn: ctx)
        }

        if let mockFactory = moduleMocks[canonicalPath] {
            return evaluateMockFactory(mockFactory, cacheKey: canonicalPath, in: ctx)
        }

        return loadModule(atCanonicalPath: canonicalPath)
    }

    // MARK: - Module Execution & Caching

    private func loadModule(atCanonicalPath canonicalPath: String) -> JSValue? {
        guard let ctx = session.context else { return nil }

        if let cached = moduleCache[canonicalPath] {
            return cached.objectForKeyedSubscript("exports")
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

        guard let source = try? String(contentsOfFile: canonicalPath, encoding: .utf8) else {
            moduleCache.removeValue(forKey: canonicalPath)
            session.throwJS("Error: Cannot read module '\(canonicalPath)'")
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

        guard let compiledCode = compileToWorkerCJS(source: source, filename: canonicalPath) else {
            moduleCache.removeValue(forKey: canonicalPath)
            return JSValue(undefinedIn: ctx)
        }

        let dirname = (canonicalPath as NSString).deletingLastPathComponent
        let scopedRequire = makeRequireFunction(fromFile: canonicalPath)
        let importMeta = makeImportMeta(
            filename: canonicalPath,
            dirname: dirname,
            isMain: canonicalPath == entrypointPath
        )
        let dynamicImport = makeDynamicImport(fromFile: canonicalPath)

        let wrapped = "(function(exports, require, module, __filename, __dirname, __vaImportMeta, __vaDynamicImport) {\n\(compiledCode)\n})"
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

        _ = fn.call(withArguments: [
            exportsObj,
            scopedRequire,
            moduleObj,
            canonicalPath,
            dirname,
            importMeta,
            dynamicImport,
        ])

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

        session.lastError = prevError
        moduleObj.setObject(true, forKeyedSubscript: "loaded" as NSString)
        return moduleObj.objectForKeyedSubscript("exports")
    }

    private func evaluateMockFactory(_ factory: JSValue, cacheKey: String, in ctx: JSContext) -> JSValue? {
        if let cached = moduleCache[cacheKey] {
            return cached.objectForKeyedSubscript("exports")
        }
        let result = factory.isObject ? (factory.call(withArguments: []) ?? factory) : factory
        if let moduleObj = JSValue(newObjectIn: ctx) {
            moduleObj.setObject(result, forKeyedSubscript: "exports" as NSString)
            moduleObj.setObject(true, forKeyedSubscript: "loaded" as NSString)
            moduleCache[cacheKey] = moduleObj
        }
        return result
    }

    private func compileToWorkerCJS(source: String, filename: String) -> String? {
        let output = compiler.transform(source: source, filename: filename, mode: .workerCJS)
        if output.exitCode != 0 {
            let msg = output.error ?? "Transform failed for '\(filename)'"
            session.throwJS(msg)
            return nil
        }
        if compiler is NoOpJSModuleCompiler {
            return output.code
        }
        return FallbackScriptTransformer.rewriteDynamicImportsAndMeta(output.code)
    }

    // MARK: - Helpers

    private func makeRequireFunction(fromFile: String) -> JSValue {
        guard let ctx = session.context else { return JSValue() }

        let requireBlock: @convention(block) (String) -> JSValue = { [weak self] specifier in
            guard let self, let ctx = self.session.context else { return JSValue() }
            return self.require(specifier: specifier, fromFile: fromFile) ?? JSValue(undefinedIn: ctx)
        }

        let resolveBlock: @convention(block) (String) -> String = { [weak self] specifier in
            guard let self else { return specifier }
            do {
                return try self.resolveSpecifier(specifier, fromFile: fromFile)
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
        meta.setObject(filename, forKeyedSubscript: "path" as NSString)
        meta.setObject((filename as NSString).lastPathComponent, forKeyedSubscript: "file" as NSString)
        meta.setObject(isMain, forKeyedSubscript: "main" as NSString)
        return meta
    }

    private func makeDynamicImport(fromFile: String) -> JSValue {
        guard let ctx = session.context else { return JSValue() }
        let req = makeRequireFunction(fromFile: fromFile)
        guard let maker = ctx.objectForKeyedSubscript("__vaMakeDynamicImport"),
              let dyn = maker.call(withArguments: [req])
        else {
            return JSValue(undefinedIn: ctx) ?? JSValue()
        }
        return dyn
    }

    private func mockKey(for specifier: String, fromFile: String) -> String {
        if NodeBuiltins.builtinSpecifiers.contains(specifier) || specifier == "bun:test" || specifier == "vitest" {
            return specifier
        }
        if let resolved = try? resolveSpecifier(specifier, fromFile: fromFile) {
            return resolved
        }
        return specifier
    }

    // MARK: - Module Resolution (FFI + Pure-Swift Fallback)

    func resolveSpecifier(_ specifier: String, fromFile: String) throws -> String {
        if NodeBuiltins.builtinSpecifiers.contains(specifier) || specifier == "bun:test" || specifier == "vitest" {
            return specifier
        }

        let safeFrom: String
        switch session.sandbox.resolvePath(fromFile, relativeTo: session.cwd) {
        case let .success(safe):
            safeFrom = safe
        case let .failure(err):
            throw err
        }

        let tsconfigPath = findNearestTsconfig(fromFile: safeFrom)
        let options = JSResolveOptions(
            conditions: ["bun", "node", "import", "require", "default"],
            mainFields: ["module", "main"],
            extensions: Self.probeExtensions,
            tsconfigPath: tsconfigPath,
            aliases: [:]
        )

        if let ffiResolved = compiler.resolve(specifier: specifier, fromFile: safeFrom, options: options) {
            switch session.sandbox.resolvePath(ffiResolved, relativeTo: session.cwd) {
            case let .success(safe):
                return safe
            case let .failure(err):
                throw err
            }
        }

        guard let fallback = fallbackResolve(specifier: specifier, fromFile: safeFrom, tsconfigPath: tsconfigPath) else {
            throw ModuleResolutionError.notFound(specifier: specifier, fromFile: fromFile)
        }

        switch session.sandbox.resolvePath(fallback, relativeTo: session.cwd) {
        case let .success(safe):
            return safe
        case let .failure(err):
            throw err
        }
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

    private func fallbackResolve(specifier: String, fromFile: String, tsconfigPath: String?) -> String? {
        let fromDir = (fromFile as NSString).deletingLastPathComponent

        // 1. Relative or absolute file path
        if specifier.hasPrefix("./") || specifier.hasPrefix("../") || specifier.hasPrefix("/") {
            let basePath = specifier.hasPrefix("/")
                ? specifier
                : (fromDir as NSString).appendingPathComponent(specifier)
            return probeFileOrDirectory(at: basePath)
        }

        // 2. tsconfig.json paths aliases
        if let tsconfigPath,
           let matched = resolveViaTsconfig(specifier: specifier, tsconfigPath: tsconfigPath)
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
                if let resolved = resolvePackageDirectory(pkgDir: pkgDir, subpath: subpath) {
                    return resolved
                }
            }
            let shimDir = ((nmDir as NSString).appendingPathComponent(".vibearbor-shims") as NSString)
                .appendingPathComponent(safeShimName)
            if FileManager.default.fileExists(atPath: shimDir) {
                if let resolved = resolvePackageDirectory(pkgDir: shimDir, subpath: subpath) {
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

    private func resolveViaTsconfig(specifier: String, tsconfigPath: String) -> String? {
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
                            if let resolved = probeFileOrDirectory(at: candidate) {
                                return resolved
                            }
                        }
                    }
                } else if specifier == pattern {
                    for target in targets {
                        let candidate = (baseDir as NSString).appendingPathComponent(target)
                        if let resolved = probeFileOrDirectory(at: candidate) {
                            return resolved
                        }
                    }
                }
            }
        }

        if baseURLRel != nil {
            let candidate = (baseDir as NSString).appendingPathComponent(specifier)
            if let resolved = probeFileOrDirectory(at: candidate) {
                return resolved
            }
        }

        return nil
    }

    private func resolvePackageDirectory(pkgDir: String, subpath: String?) -> String? {
        let pkgJSONPath = (pkgDir as NSString).appendingPathComponent("package.json")
        if let data = FileManager.default.contents(atPath: pkgJSONPath),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            if let exports = json["exports"] {
                let key = subpath.map { "./\($0)" } ?? "."
                if let target = resolveExportsEntry(exports: exports, key: key) {
                    let full = (pkgDir as NSString).appendingPathComponent(target)
                    if let probed = probeFileOrDirectory(at: full) {
                        return probed
                    }
                }
            }

            if subpath == nil {
                for field in ["module", "main"] {
                    if let entry = json[field] as? String, !entry.isEmpty {
                        let full = (pkgDir as NSString).appendingPathComponent(entry)
                        if let probed = probeFileOrDirectory(at: full) {
                            return probed
                        }
                    }
                }
            }
        }

        if let subpath {
            let full = (pkgDir as NSString).appendingPathComponent(subpath)
            return probeFileOrDirectory(at: full)
        }
        return probeFileOrDirectory(at: pkgDir)
    }

    private func resolveExportsEntry(exports: Any, key: String) -> String? {
        if let str = exports as? String {
            return key == "." ? str : nil
        }
        guard let dict = exports as? [String: Any] else { return nil }

        // If keys start with ".", treat as subpath map; otherwise condition map for "."
        let isSubpathMap = dict.keys.contains { $0.hasPrefix(".") }
        if isSubpathMap {
            if let direct = dict[key] {
                return resolveExportsCondition(direct)
            }
            for (pattern, val) in dict where pattern.contains("*") {
                if let starIdx = pattern.firstIndex(of: "*") {
                    let prefix = String(pattern[..<starIdx])
                    let suffix = String(pattern[pattern.index(after: starIdx)...])
                    if key.hasPrefix(prefix), key.hasSuffix(suffix), key.count >= prefix.count + suffix.count {
                        let start = key.index(key.startIndex, offsetBy: prefix.count)
                        let end = key.index(key.endIndex, offsetBy: -suffix.count)
                        let wildcard = String(key[start..<end])
                        if let resolved = resolveExportsCondition(val) {
                            return resolved.replacingOccurrences(of: "*", with: wildcard)
                        }
                    }
                }
            }
            return nil
        } else if key == "." {
            return resolveExportsCondition(dict)
        }
        return nil
    }

    private func resolveExportsCondition(_ value: Any) -> String? {
        if let str = value as? String {
            return str
        }
        if let arr = value as? [Any] {
            for item in arr {
                if let hit = resolveExportsCondition(item) { return hit }
            }
            return nil
        }
        guard let dict = value as? [String: Any] else { return nil }
        for cond in ["bun", "node", "import", "require", "default"] {
            if let entry = dict[cond], let resolved = resolveExportsCondition(entry) {
                return resolved
            }
        }
        return nil
    }

    private func probeFileOrDirectory(at rawPath: String) -> String? {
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
               let fromPkg = resolvePackageDirectory(pkgDir: normalized, subpath: nil)
            {
                return fromPkg
            }
            for ext in Self.probeExtensions {
                let indexCandidate = (normalized as NSString).appendingPathComponent("index" + ext)
                var idxDir: ObjCBool = false
                if fm.fileExists(atPath: indexCandidate, isDirectory: &idxDir), !idxDir.boolValue {
                    return indexCandidate
                }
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
    function __vaMakeDynamicImport(req) {
        return function(specifier) {
            return new Promise(function(resolve, reject) {
                try {
                    resolve(req(String(specifier)));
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
        _ = filename
        let tsStripped = stripTypeScriptSyntax(source)
        let lowered = lowerESMToWorkerCJS(tsStripped)
        return rewriteDynamicImportsAndMeta(lowered)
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

    private static func stripTypeScriptSyntax(_ source: String) -> String {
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

        // Variable declarations: `(const|let|var) ident: Type =`
        let varPattern = #"\b(const|let|var)\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*:\s*[^=;{}()\n]+(?==)"#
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

    private struct ImportBinding {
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
              if (mod && mod.__esModule) return mod;
              const ns = { __esModule: true, default: mod };
              if (mod && (typeof mod === "object" || typeof mod === "function")) {
                for (const k of Object.keys(mod)) {
                  if (k !== "default" && !Object.prototype.hasOwnProperty.call(ns, k)) {
                    Object.defineProperty(ns, k, { enumerable: true, get: () => mod[k] });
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
                  Object.defineProperty(toExports, k, { enumerable: true, get: () => fromMod[k] });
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
            header.append("Object.defineProperty(exports, \(keyLit), { enumerable: true, get: () => \(resolvedExpr) });")
        }

        header.append(contentsOf: importStmts)
        header.append(bodyCode)
        return header.joined(separator: "\n")
    }

    private struct ParsedImport {
        let jsStatement: String
        let bindings: [String: ImportBinding]
        let needsToESM: Bool
    }

    private static func parseImportStatement(_ trimmed: String, counter: inout Int) -> ParsedImport? {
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
            let inner = String(remainder[remainder.index(after: braceStart)..<braceEnd])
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

    private struct ParsedExport {
        let importStmts: [String]
        let getters: [(String, String)]
        let bodyCode: String
        let needsToESM: Bool
        let needsExportStar: Bool
    }

    private static func parseExportStatement(_ raw: String, trimmed: String, counter: inout Int) -> ParsedExport? {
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
            for rawSpec in m[1].split(separator: ",") {
                let item = rawSpec.trimmingCharacters(in: .whitespacesAndNewlines)
                if item.isEmpty || item.hasPrefix("type ") { continue }
                let parts = item.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                if parts.count == 3 && parts[1] == "as" {
                    getters.append((parts[2], "\(tmp).\(parts[0])"))
                } else if let name = parts.first {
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
            for rawSpec in m[1].split(separator: ",") {
                let item = rawSpec.trimmingCharacters(in: .whitespacesAndNewlines)
                if item.isEmpty || item.hasPrefix("type ") { continue }
                let parts = item.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                if parts.count == 3 && parts[1] == "as" {
                    getters.append((parts[2], parts[0]))
                } else if let name = parts.first {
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
            let afterDefault = trimmed.replacingOccurrences(of: #"^export\s+default\s+"#, with: "", options: .regularExpression)
            if let fnMatch = matchRegex(#"^(?:async\s+)?function\*?\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, in: afterDefault), fnMatch.count == 2 {
                return ParsedExport(
                    importStmts: [],
                    getters: [("default", fnMatch[1])],
                    bodyCode: afterDefault + "\n",
                    needsToESM: false,
                    needsExportStar: false
                )
            }
            if let clsMatch = matchRegex(#"^class\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, in: afterDefault), clsMatch.count == 2 {
                return ParsedExport(
                    importStmts: [],
                    getters: [("default", clsMatch[1])],
                    bodyCode: afterDefault + "\n",
                    needsToESM: false,
                    needsExportStar: false
                )
            }
            let defaultName = "__vibearbor_default__"
            if afterDefault.hasPrefix("function") {
                let namedFn = afterDefault.replacingOccurrences(of: #"^function\s*\("#, with: "function \(defaultName)(", options: .regularExpression)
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
        let afterExportTrimmed = trimmed.replacingOccurrences(of: #"^export\s+"#, with: "", options: .regularExpression)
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

    private static func rewriteImportedIdentifiers(in source: String, bindings: [String: ImportBinding]) -> String {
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

            if isIdentStart(chars[i]) {
                var j = i + 1
                while j < n && isIdentCont(chars[j]) { j += 1 }
                let ident = String(chars[i..<j])

                if let binding = bindings[ident] {
                    // Skip member access `.ident`
                    let prevNonWs = lastNonWhitespace(in: out)
                    let isMemberProp = prevNonWs == "."
                    // Check if object property key `ident:`
                    let nextNonWsIdx = skipWhitespace(chars, from: j)
                    let isObjectKey = nextNonWsIdx < n && chars[nextNonWsIdx] == ":"
                    // Check if preceded by declaration keyword
                    let precededByDecl = endsWithDeclKeyword(out)

                    if !isMemberProp && !isObjectKey && !precededByDecl {
                        let expr = bindingExpr(binding)
                        // Check direct function call `ident(` -> `(0, imp.prop)(`
                        if nextNonWsIdx < n && chars[nextNonWsIdx] == "(", binding.importedProp != nil {
                            out.append(contentsOf: "(0, \(expr))")
                        } else if isShorthandObjectProp(chars: chars, out: out, identEnd: j) {
                            out.append(contentsOf: "\(ident): \(expr)")
                        } else {
                            out.append(contentsOf: expr)
                        }
                        i = j
                        continue
                    }
                }

                out.append(contentsOf: ident)
                i = j
                continue
            }

            out.append(chars[i])
            i += 1
        }

        return String(out)
    }

    private static func isShorthandObjectProp(chars: [Character], out: [Character], identEnd: Int) -> Bool {
        let prev = lastNonWhitespace(in: out)
        let nextIdx = skipWhitespace(chars, from: identEnd)
        let next: Character? = nextIdx < chars.count ? chars[nextIdx] : nil
        return (prev == "{" || prev == ",") && (next == "," || next == "}")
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

    private static func bindingExpr(_ binding: ImportBinding) -> String {
        guard let prop = binding.importedProp else { return binding.tempVar }
        if isSimpleIdent(prop) {
            return "\(binding.tempVar).\(prop)"
        }
        let lit = jsonStringLiteral(prop) ?? "\"\""
        return "\(binding.tempVar)[\(lit)]"
    }

    /// Splits source into top-level statements preserving whitespace/newlines cleanly so multiline imports/exports are parsed intact.
    private static func splitTopLevelStatements(_ source: String) -> [String] {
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

    private static func matchRegex(_ pattern: String, in input: String) -> [String]? {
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

    private static func skipLiteralOrComment(_ chars: [Character], at i: Int) -> Int? {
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

    private static func skipWhitespace(_ chars: [Character], from start: Int) -> Int {
        var i = start
        while i < chars.count && chars[i].isWhitespace { i += 1 }
        return i
    }

    private static func isIdentStart(_ c: Character) -> Bool {
        c.isLetter || c == "_" || c == "$"
    }

    private static func isIdentCont(_ c: Character) -> Bool {
        isIdentStart(c) || c.isNumber
    }

    private static func isSimpleIdent(_ s: String) -> Bool {
        guard let first = s.first, isIdentStart(first) else { return false }
        return s.dropFirst().allSatisfy(isIdentCont)
    }

    private static func jsonStringLiteral(_ value: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let str = String(data: data, encoding: .utf8),
              str.count >= 2
        else { return nil }
        return String(str.dropFirst().dropLast())
    }
}
